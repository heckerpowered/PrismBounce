package prism.primary;

import java.nio.*;
import java.util.*;
import org.lwjgl.system.*;
import org.lwjgl.vulkan.*;
import static org.lwjgl.vulkan.VK10.*;
import static org.lwjgl.vulkan.VK12.*;
import static org.lwjgl.vulkan.KHRAccelerationStructure.*;
import static prism.primary.PrimaryCompute.check;

/** Builds one triangle BLAS per spatial section and an instance TLAS on the render queue. */
final class HardwareScene implements AutoCloseable {
    private record Buffer(long handle,long memory,long size,long address,long allocated) {}
    private record Acceleration(long handle,long address,Buffer storage,long scratchBytes) {}
    private record Section(int x,int y,int z) {}
    private record Batch(int first,int vertices,Acceleration acceleration) {}
    private final VkDevice device;
    private final List<Buffer> buffers=new ArrayList<>();
    private final List<Acceleration> structures=new ArrayList<>();
    private final List<Batch> batches=new ArrayList<>();
    private Buffer vertices, remap, instances, scratch;
    private Acceleration top;
    private long scratchAddress;
    private boolean recorded;

    static boolean available(VkDevice device) {
        return device.getCapabilities().VK_KHR_acceleration_structure
            && device.getCapabilities().VK_KHR_ray_query;
    }

    HardwareScene(VkDevice device,int[] map,IntBuffer owners) {
        this.device=device;
        try(var s=MemoryStack.stackPush()){
            if(map[2]!=0x314d4250)throw new IllegalArgumentException("Expected PBM1 input");
            int triangleCount=map[4], triangleOffset=Math.addExact(6,Math.multiplyExact(10,map[3]));
            if(triangleCount<1 || triangleCount>=1<<24 ||
                triangleOffset+(long)triangleCount*16>2L+map[0])
                throw new IllegalArgumentException("Invalid PBM1 size or 24-bit instance index");
            var groups=new LinkedHashMap<Section,List<Integer>>();
            if(owners.remaining()!=3*triangleCount)throw new IllegalArgumentException("Section ownership does not match PBM1");
            var table=owners.duplicate();
            for(int i=0;i<triangleCount;i++){
                var key=new Section(table.get(),table.get(),table.get());
                groups.computeIfAbsent(key,ignored->new ArrayList<>()).add(i);
            }
            var props=VkPhysicalDeviceAccelerationStructurePropertiesKHR.calloc(s).sType$Default();
            VK11.vkGetPhysicalDeviceProperties2(device.getPhysicalDevice(),
                VkPhysicalDeviceProperties2.calloc(s).sType$Default().pNext(props.address()));
            if(groups.size()>props.maxInstanceCount())throw new IllegalArgumentException("Too many TLAS instances");
            int input=VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT_KHR|VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT;
            vertices=buffer(s,36L*triangleCount,input,true);
            remap=buffer(s,4L*triangleCount,VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,true);
            instances=buffer(s,(long)VkAccelerationStructureInstanceKHR.SIZEOF*groups.size(),input,true);
            long biggest=0;
            int first=0;
            try(var maps=MemoryStack.stackPush()){
                var xyz=map(maps,vertices);
                try{
                    var ids=map(maps,remap);
                    try{
                        var data=map(maps,instances);
                        try{
                            var instance=VkAccelerationStructureInstanceKHR.create(MemoryUtil.memAddress(data));
                            for(var entry:groups.entrySet()){
                                var section=entry.getKey();
                                var indices=entry.getValue();
                                if(indices.size()>props.maxPrimitiveCount())throw new IllegalArgumentException("Too many BLAS triangles");
                                for(int id:indices){
                                    ids.putInt(id);
                                    int p=triangleOffset+16*id;
                                    for(int v=0;v<3;v++){
                                        xyz.putFloat(Float.intBitsToFloat(map[p+3*v])-16f*section.x);
                                        xyz.putFloat(Float.intBitsToFloat(map[p+3*v+1])-16f*section.y);
                                        xyz.putFloat(Float.intBitsToFloat(map[p+3*v+2])-16f*section.z);
                                    }
                                }
                                try(var t=MemoryStack.stackPush()){
                                    var child=create(t,triangles(t,first,indices.size()),indices.size(),false);
                                    biggest=Math.max(biggest,child.scratchBytes);
                                    batches.add(new Batch(first,indices.size(),child));
                                    var tr=instance.transform();
                                    for(int i=0;i<12;i++)tr.matrix(i,0f);
                                    tr.matrix(0,1f).matrix(5,1f).matrix(10,1f);
                                    tr.matrix(3,16f*section.x).matrix(7,16f*section.y).matrix(11,16f*section.z);
                                    instance.instanceCustomIndex(first).mask(255).instanceShaderBindingTableRecordOffset(0)
                                        .flags(VK_GEOMETRY_INSTANCE_TRIANGLE_FACING_CULL_DISABLE_BIT_KHR)
                                        .accelerationStructureReference(child.address);
                                    data.position(data.position()+VkAccelerationStructureInstanceKHR.SIZEOF);
                                    if(data.hasRemaining())instance=VkAccelerationStructureInstanceKHR.create(MemoryUtil.memAddress(data));
                                }
                                first+=indices.size();
                            }
                        } finally { vkUnmapMemory(device,instances.memory); }
                    } finally { vkUnmapMemory(device,remap.memory); }
                } finally { vkUnmapMemory(device,vertices.memory); }
            }
            top=create(s,instanceGeometry(s),batches.size(),true);
            int alignment=props.minAccelerationStructureScratchOffsetAlignment();
            scratch=buffer(s,Math.max(biggest,top.scratchBytes)+alignment-1L,
                VK_BUFFER_USAGE_STORAGE_BUFFER_BIT|VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT,false);
            scratchAddress=(scratch.address+alignment-1L)&-((long)alignment);
            System.out.printf("PRISM_RT_PREPARED BLAS=%d TLAS=1 triangles=%d scratchBytes=%d allocationsBytes=%d ASBytes=%d%n",
                batches.size(),triangleCount,scratch.size,buffers.stream().mapToLong(Buffer::allocated).sum(),
                structures.stream().mapToLong(item->item.storage.allocated).sum());
        } catch(RuntimeException | Error e){close();throw e;}
    }

    private ByteBuffer map(MemoryStack s,Buffer buffer){
        var ptr=s.mallocPointer(1);
        check(vkMapMemory(device,buffer.memory,0,buffer.size,0,ptr),"AS input map");
        return MemoryUtil.memByteBuffer(ptr.get(0),Math.toIntExact(buffer.size)).order(ByteOrder.nativeOrder());
    }
    private Buffer buffer(MemoryStack s,long size,int usage,boolean host){
        var out=s.mallocLong(1);
        check(vkCreateBuffer(device,VkBufferCreateInfo.calloc(s).sType$Default().size(size).usage(usage)
            .sharingMode(VK_SHARING_MODE_EXCLUSIVE),null,out),"AS buffer");
        long handle=out.get(0), memory=0;
        try{
            var req=VkMemoryRequirements.calloc(s);
            vkGetBufferMemoryRequirements(device,handle,req);
            var types=VkPhysicalDeviceMemoryProperties.calloc(s);
            vkGetPhysicalDeviceMemoryProperties(device.getPhysicalDevice(),types);
            int required=host?VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT|VK_MEMORY_PROPERTY_HOST_COHERENT_BIT:VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
            int type=0;
            for(;type<types.memoryTypeCount();type++)
                if(((req.memoryTypeBits()>>>type)&1)!=0 && (types.memoryTypes(type).propertyFlags()&required)==required)break;
            if(type==types.memoryTypeCount())throw new IllegalStateException("No compatible AS memory type");
            boolean addressable=(usage&VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT)!=0;
            var info=VkMemoryAllocateInfo.calloc(s).sType$Default().allocationSize(req.size()).memoryTypeIndex(type);
            if(addressable) info.pNext(VkMemoryAllocateFlagsInfo.calloc(s).sType$Default()
                .flags(VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT).address());
            check(vkAllocateMemory(device,info,null,out),"AS memory");
            memory=out.get(0);
            check(vkBindBufferMemory(device,handle,memory,0),"AS bind");
            long address=addressable?vkGetBufferDeviceAddress(device,VkBufferDeviceAddressInfo.calloc(s).sType$Default().buffer(handle)):0;
            if(addressable&&address==0)throw new IllegalStateException("AS buffer has no device address");
            var buffer=new Buffer(handle,memory,size,address,req.size());
            buffers.add(buffer);
            return buffer;
        }catch(RuntimeException | Error e){vkDestroyBuffer(device,handle,null);if(memory!=0)vkFreeMemory(device,memory,null);throw e;}
    }
    private VkAccelerationStructureGeometryKHR.Buffer triangles(MemoryStack s,int first,int count){
        var g=VkAccelerationStructureGeometryKHR.calloc(1,s);
        g.get(0).sType$Default().geometryType(VK_GEOMETRY_TYPE_TRIANGLES_KHR).geometry().triangles()
            .sType$Default().vertexFormat(VK_FORMAT_R32G32B32_SFLOAT).vertexStride(12)
            .maxVertex(3*count-1).indexType(KHRAccelerationStructure.VK_INDEX_TYPE_NONE_KHR)
            .vertexData().deviceAddress(vertices.address+36L*first);
        return g;
    }
    private VkAccelerationStructureGeometryKHR.Buffer instanceGeometry(MemoryStack s){
        var g=VkAccelerationStructureGeometryKHR.calloc(1,s);
        g.get(0).sType$Default().geometryType(VK_GEOMETRY_TYPE_INSTANCES_KHR).geometry().instances()
            .sType$Default().arrayOfPointers(false).data().deviceAddress(instances.address);
        return g;
    }
    private VkAccelerationStructureBuildGeometryInfoKHR info(MemoryStack s,VkAccelerationStructureGeometryKHR.Buffer g,boolean topLevel){
        return VkAccelerationStructureBuildGeometryInfoKHR.calloc(s).sType$Default()
            .type(topLevel?VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_KHR:VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR)
            .mode(VK_BUILD_ACCELERATION_STRUCTURE_MODE_BUILD_KHR)
            .flags(VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR).geometryCount(g.remaining()).pGeometries(g);
    }
    private Acceleration create(MemoryStack s,VkAccelerationStructureGeometryKHR.Buffer g,int count,boolean topLevel){
        var sizes=VkAccelerationStructureBuildSizesInfoKHR.calloc(s).sType$Default();
        var build=info(s,g,topLevel);
        vkGetAccelerationStructureBuildSizesKHR(device,VK_ACCELERATION_STRUCTURE_BUILD_TYPE_DEVICE_KHR,build,s.ints(count),sizes);
        var backing=buffer(s,sizes.accelerationStructureSize(),
            VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_STORAGE_BIT_KHR|VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT,false);
        var out=s.mallocLong(1);
        check(vkCreateAccelerationStructureKHR(device,VkAccelerationStructureCreateInfoKHR.calloc(s).sType$Default()
            .type(build.type()).buffer(backing.handle).size(sizes.accelerationStructureSize()),null,out),"create AS");
        long handle=out.get(0);
        long address=topLevel?0:vkGetAccelerationStructureDeviceAddressKHR(device,
            VkAccelerationStructureDeviceAddressInfoKHR.calloc(s).sType$Default().accelerationStructure(handle));
        var item=new Acceleration(handle,address,backing,sizes.buildScratchSize());
        structures.add(item);
        if(!topLevel&&address==0)throw new IllegalStateException("BLAS has no address");
        return item;
    }

    long descriptor(){return top.handle;}
    long primitiveMap(){return remap.handle;}
    long primitiveMapBytes(){return remap.size;}
    void recordOnce(VkCommandBuffer cmd){
        if(recorded)return;
        for(var batch:batches){
            try(var s=MemoryStack.stackPush()){
                recordBuild(cmd,s,triangles(s,batch.first,batch.vertices),batch.vertices,false,batch.acceleration);
                barrier(cmd,s,VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
                    VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR|VK_ACCESS_ACCELERATION_STRUCTURE_WRITE_BIT_KHR);
            }
        }
        try(var s=MemoryStack.stackPush()){
            recordBuild(cmd,s,instanceGeometry(s),batches.size(),true,top);
            barrier(cmd,s,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR);
        }
        recorded=true;
        System.out.println("PRISM_RT_BUILDS_RECORDED");
    }
    private void recordBuild(VkCommandBuffer cmd,MemoryStack s,VkAccelerationStructureGeometryKHR.Buffer geometry,int count,boolean topLevel,Acceleration target){
        var builds=VkAccelerationStructureBuildGeometryInfoKHR.calloc(1,s);
        builds.get(0).set(info(s,geometry,topLevel)).dstAccelerationStructure(target.handle).scratchData().deviceAddress(scratchAddress);
        var range=VkAccelerationStructureBuildRangeInfoKHR.calloc(s).primitiveCount(count);
        vkCmdBuildAccelerationStructuresKHR(cmd,builds,s.pointers(range.address()));
    }
    private static void barrier(VkCommandBuffer cmd,MemoryStack s,int dstStage,int dstAccess){
        var m=VkMemoryBarrier.calloc(1,s);
        m.get(0).sType$Default().srcAccessMask(VK_ACCESS_ACCELERATION_STRUCTURE_WRITE_BIT_KHR).dstAccessMask(dstAccess);
        vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,dstStage,0,m,null,null);
    }
    public void close(){
        for(int i=structures.size()-1;i>=0;i--)vkDestroyAccelerationStructureKHR(device,structures.get(i).handle,null);
        structures.clear();
        for(var b:buffers){vkDestroyBuffer(device,b.handle,null);vkFreeMemory(device,b.memory,null);}
        buffers.clear();
    }
}
