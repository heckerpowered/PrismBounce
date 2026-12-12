package prism.primary;

import java.nio.*;
import java.util.*;
import org.lwjgl.system.*;
import org.lwjgl.vulkan.*;
import static org.lwjgl.vulkan.VK10.*;
import static org.lwjgl.vulkan.VK12.*;
import static org.lwjgl.vulkan.KHRAccelerationStructure.*;
import static org.lwjgl.vulkan.KHROpacityMicromap.*;
import static org.lwjgl.vulkan.EXTOpacityMicromap.*;
import static org.lwjgl.vulkan.NVClusterAccelerationStructure.*;
import static org.lwjgl.vulkan.NVPartitionedAccelerationStructure.*;
import static prism.primary.PrimaryCompute.check;

/** Builds opaque and alpha-aware BLAS per spatial section and an instance TLAS on the render queue. */
final class HardwareScene implements AutoCloseable {
    private record Buffer(long handle,long memory,long size,long address,long allocated) {}
    private record Acceleration(long handle,long address,Buffer storage,long scratchBytes) {}
    private record Section(int x,int y,int z,boolean opaque,boolean glass) {
        // A glass-only query can skip every opaque instance.
        int mask(){return glass ? 4 : opaque ? 1 : 2;}
    }
    private record Batch(int first,int vertices,int mapped,Acceleration acceleration,Section section) {
        Batch withStructure(Acceleration replacement){return new Batch(first,vertices,mapped,replacement,section);}
    }
    private record Partition(int x,int z) {}
    private record Span(int first,int count) {}
    private final VkDevice device;
    private final List<Buffer> buffers=new ArrayList<>();
    private final List<Acceleration> structures=new ArrayList<>();
    private final List<Batch> batches=new ArrayList<>();
    private Buffer vertices, remap, instances, scratch;
    private Acceleration top;
    private final boolean clustered;
    private final boolean partitioned;
    private Buffer partitionedTop,partitionedInstances,partitionedCommand,partitionedCommandCount;
    private int partitionCount,maxPartitionInstances;
    private Buffer clusterIndices,clusterArgs,clusterRefs,clusterStorage;
    private Buffer clusterBottomArgs,clusterBottomRefs,clusterBottomStorage;
    private Buffer clusterCountBuffer,clusterBottomCountBuffer;
    private int clusterScratchAlignment,clusterStorageAlignment,clusterBottomStorageAlignment;
    private int clusterCount,clusterCapacity,maxClustersPerBottom,totalClusterTriangles;
    private long scratchAddress;
    private boolean recorded;
    private static final int AS_STORAGE=VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_STORAGE_BIT_KHR
        | VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT;
    private static final long PAGE_BYTES=8L<<20;
    private final long copyBudget=Math.max(1,Integer.getInteger("prism.rt.compactMiB",64))*1048576L;
    private enum Compaction { DISABLED, BUILD, AWAIT_SIZES, COPY, COPY_RECORDED, AWAIT_COPY, DONE }
    private Compaction compaction=Compaction.DISABLED;
    private long sizeQueries;
    private long[] compactSizes;
    private int nextCopy;
    private boolean releaseInputsPending;
    private final Set<Acceleration> retired=new HashSet<>();
    private Buffer opacityIndices,microData,microLayout;
    private Acceleration opacityMicromap;
    private long extMicromap;
    private int microCount,microLevel,microBlockBytes;
    private long microDataAddress;

    static boolean available(VkDevice device) {
        return device.getCapabilities().VK_KHR_acceleration_structure
            && device.getCapabilities().VK_KHR_ray_query;
    }

    HardwareScene(VkDevice device,int[] map,NativeRayData rays,RayVariants variants) {
        this.device=device;
        this.clustered=variants.clustered();
        this.partitioned=variants.partitioned();
        try(var s=MemoryStack.stackPush()){
            if(map[2]!=0x314d4250)throw new IllegalArgumentException("Expected PBM1 input");
            int triangleCount=map[4], triangleOffset=Math.addExact(6,Math.multiplyExact(10,map[3]));
            if(triangleCount<1 || triangleCount>=1<<24 ||
                triangleOffset+(long)triangleCount*16>2L+map[0])
                throw new IllegalArgumentException("Invalid PBM1 size or 24-bit instance index");
            var owners=rays.owners();
            var groups=new LinkedHashMap<Section,List<Integer>>();
            if(owners.remaining()!=3*triangleCount)throw new IllegalArgumentException("Section ownership does not match PBM1");
            var table=owners.duplicate();
            for(int i=0;i<triangleCount;i++){
                int material=map[triangleOffset+16*i+15];
                int descriptor=2+map[0]+4+8*material;
                boolean opaque=map[descriptor+3]==0 && map[descriptor+7]==0;
                var key=new Section(table.get(),table.get(),table.get(),opaque,map[descriptor+7]!=0);
                groups.computeIfAbsent(key,ignored->new ArrayList<>()).add(i);
            }
            var props=VkPhysicalDeviceAccelerationStructurePropertiesKHR.calloc(s).sType$Default();
            VK11.vkGetPhysicalDeviceProperties2(device.getPhysicalDevice(),
                VkPhysicalDeviceProperties2.calloc(s).sType$Default().pNext(props.address()));
            if(groups.size()>props.maxInstanceCount())throw new IllegalArgumentException("Too many TLAS instances");
            if(RayVariants.compact() && !clustered && !partitioned){
                var out=s.mallocLong(1);
                check(vkCreateQueryPool(device,VkQueryPoolCreateInfo.calloc(s).sType$Default()
                    .queryType(VK_QUERY_TYPE_ACCELERATION_STRUCTURE_COMPACTED_SIZE_KHR).queryCount(groups.size()),
                    null,out),"BLAS size query pool");
                sizeQueries=out.get(0);
                compaction=Compaction.BUILD;
            }
            int input=VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT_KHR|VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT;
            vertices=buffer(s,36L*triangleCount,input,true);
            remap=buffer(s,4L*triangleCount,VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,true);
            instances=buffer(s,(long)VkAccelerationStructureInstanceKHR.SIZEOF*groups.size(),
                input|(clustered||sizeQueries!=0?VK_BUFFER_USAGE_TRANSFER_DST_BIT:0),true);
            long biggest=0;
            // An EXT BLAS needs the count of non-special indices, including
            // repeated references, rather than the number of distinct maps.
            var mappedCounts=new HashMap<Section,Integer>();
            if(rays.opacity()!=null && !clustered)
                biggest=prepareMicromap(s,triangleCount,input,rays.opacity(),groups,mappedCounts);
            biggest=Math.max(biggest,prepareBatches(groups,mappedCounts,props.maxPrimitiveCount()));
            int batchIndex=0;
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
                                var batch=batches.get(batchIndex++);
                                for(int id:indices){
                                    ids.putInt(id);
                                    int p=triangleOffset+16*id;
                                    for(int v=0;v<3;v++){
                                        xyz.putFloat(Float.intBitsToFloat(map[p+3*v])-16f*section.x);
                                        xyz.putFloat(Float.intBitsToFloat(map[p+3*v+1])-16f*section.y);
                                        xyz.putFloat(Float.intBitsToFloat(map[p+3*v+2])-16f*section.z);
                                    }
                                }
                                var tr=instance.transform();
                                for(int i=0;i<12;i++)tr.matrix(i,0f);
                                tr.matrix(0,1f).matrix(5,1f).matrix(10,1f);
                                tr.matrix(3,16f*section.x).matrix(7,16f*section.y).matrix(11,16f*section.z);
                                instance.instanceCustomIndex(batch.first).mask(section.mask()).instanceShaderBindingTableRecordOffset(0)
                                    .flags(VK_GEOMETRY_INSTANCE_TRIANGLE_FACING_CULL_DISABLE_BIT_KHR
                                        | (section.opaque ? VK_GEOMETRY_INSTANCE_FORCE_OPAQUE_BIT_KHR : 0))
                                    .accelerationStructureReference(batch.acceleration==null?0:batch.acceleration.address);
                                data.position(data.position()+VkAccelerationStructureInstanceKHR.SIZEOF);
                                if(data.hasRemaining())instance=VkAccelerationStructureInstanceKHR.create(MemoryUtil.memAddress(data));
                            }
                        } finally { vkUnmapMemory(device,instances.memory); }
                    } finally { vkUnmapMemory(device,remap.memory); }
                } finally { vkUnmapMemory(device,vertices.memory); }
            }
            if(clustered)biggest=Math.max(biggest,prepareClusters(s,triangleCount,input));
            long topScratch;
            if(partitioned)topScratch=preparePartitionedTop(s,input);
            else{
                top=create(s,instanceGeometry(s),batches.size(),true);
                topScratch=top.scratchBytes;
            }
            int alignment=Math.max(props.minAccelerationStructureScratchOffsetAlignment(),clusterScratchAlignment);
            scratch=buffer(s,Math.max(biggest,topScratch)+alignment-1L,
                VK_BUFFER_USAGE_STORAGE_BUFFER_BIT|VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT,false);
            scratchAddress=align(scratch.address,alignment);
            System.out.printf("PRISM_RT_PREPARED BLAS=%d TLAS=1 triangles=%d scratchBytes=%d allocationsBytes=%d ASBytes=%d%n",
                batches.size(),triangleCount,scratch.size,buffers.stream().mapToLong(Buffer::allocated).sum(),
                structures.stream().map(Acceleration::storage).distinct().mapToLong(Buffer::allocated).sum());
        } catch(RuntimeException | Error e){close();throw e;}
    }

    private List<Span> splitBatch(Batch batch){
        var spans=new ArrayList<Span>();
        for(int i=0;i<batch.vertices;i+=clusterCapacity)
            spans.add(new Span(batch.first+i,Math.min(clusterCapacity,batch.vertices-i)));
        return spans;
    }

    private void writeCluster(VkClusterAccelerationStructureBuildTriangleClusterInfoNV item,Span span){
        item.clusterID(span.first).clusterFlags(0).triangleCount(span.count).vertexCount(3*span.count)
            .positionTruncateBitCount(0).indexType(VK_CLUSTER_ACCELERATION_STRUCTURE_INDEX_FORMAT_8BIT_NV)
            .indexBufferStride((short)1).vertexBufferStride((short)12)
            .indexBuffer(clusterIndices.address).vertexBuffer(vertices.address+36L*span.first);
    }
    private static long align(long ptr,int alignment){return (ptr+alignment-1L)&-((long)alignment);}
    private Buffer indirectBuffer(MemoryStack s,long size,int input,boolean host){
        return buffer(s,size,input|VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT|VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,host);
    }
    private Buffer integerBuffer(MemoryStack s,int v,int input){
        var buffer=indirectBuffer(s,4,input,true);
        var ptr=map(s,buffer);
        try{ptr.putInt(v);}finally{vkUnmapMemory(device,buffer.memory);}
        return buffer;
    }

    private long prepareClusters(MemoryStack s,int triangles,int input){
        var cap=device.getCapabilities();
        if(!cap.VK_NV_cluster_acceleration_structure || cap.vkGetClusterAccelerationStructureBuildSizesNV==0 ||
            cap.vkCmdBuildClusterAccelerationStructureIndirectNV==0)
            throw new IllegalStateException("CLAS not enabled on game logical device");
        var physical=VkPhysicalDeviceClusterAccelerationStructurePropertiesNV.calloc(s).sType$Default();
        VK11.vkGetPhysicalDeviceProperties2(device.getPhysicalDevice(),
            VkPhysicalDeviceProperties2.calloc(s).sType$Default().pNext(physical.address()));
        var limits=physical;
        clusterCapacity=Math.min(64,Math.min(limits.maxTrianglesPerCluster(),limits.maxVerticesPerCluster()/3));
        if(clusterCapacity<=0)throw new IllegalStateException("Invalid cluster limits");
        clusterScratchAlignment=limits.clusterScratchByteAlignment();
        clusterStorageAlignment=limits.clusterByteAlignment();
        clusterBottomStorageAlignment=limits.clusterBottomLevelByteAlignment();
        for(var batch:batches){
            int slots=(batch.vertices+clusterCapacity-1)/clusterCapacity;
            clusterCount=Math.addExact(clusterCount,slots);
            maxClustersPerBottom=Math.max(maxClustersPerBottom,slots);
        }
        totalClusterTriangles=triangles;
        clusterIndices=indirectBuffer(s,3L*clusterCapacity,input,true);
        clusterArgs=indirectBuffer(s,(long)clusterCount*VkClusterAccelerationStructureBuildTriangleClusterInfoNV.SIZEOF,input,true);
        clusterBottomArgs=indirectBuffer(s,(long)batches.size()*VkClusterAccelerationStructureBuildClustersBottomLevelInfoNV.SIZEOF,input,true);
        clusterCountBuffer=integerBuffer(s,clusterCount,input);
        clusterBottomCountBuffer=integerBuffer(s,batches.size(),input);
        clusterRefs=indirectBuffer(s,8L*clusterCount,input,false);
        clusterBottomRefs=indirectBuffer(s,8L*batches.size(),input|VK_BUFFER_USAGE_TRANSFER_SRC_BIT,false);
        var indices=map(s,clusterIndices);
        try{for(int i=0;i<3*clusterCapacity;i++)indices.put((byte)i);}
        finally{vkUnmapMemory(device,clusterIndices.memory);}
        var clusterBytes=map(s,clusterArgs);
        try{
            var blasBytes=map(s,clusterBottomArgs);
            try{
                MemoryUtil.memSet(MemoryUtil.memAddress(clusterBytes),0,clusterBytes.remaining());
                MemoryUtil.memSet(MemoryUtil.memAddress(blasBytes),0,blasBytes.remaining());
                var items=VkClusterAccelerationStructureBuildTriangleClusterInfoNV.create(MemoryUtil.memAddress(clusterBytes),clusterCount);
                var bottoms=VkClusterAccelerationStructureBuildClustersBottomLevelInfoNV.create(MemoryUtil.memAddress(blasBytes),batches.size());
                int ordinal=0;
                for(int b=0;b<batches.size();b++){
                    var batch=batches.get(b);
                    int firstCluster=ordinal;
                    for(var span:splitBatch(batch))writeCluster(items.get(ordinal++),span);
                    bottoms.get(b).clusterReferencesCount(ordinal-firstCluster).clusterReferencesStride(8)
                        .clusterReferences(clusterRefs.address+8L*firstCluster);
                }
            }finally{vkUnmapMemory(device,clusterBottomArgs.memory);}
        }finally{vkUnmapMemory(device,clusterArgs.memory);}
        var cs=VkAccelerationStructureBuildSizesInfoKHR.calloc(s).sType$Default();
        var bs=VkAccelerationStructureBuildSizesInfoKHR.calloc(s).sType$Default();
        vkGetClusterAccelerationStructureBuildSizesNV(device,clusterInput(s,false),cs);
        vkGetClusterAccelerationStructureBuildSizesNV(device,clusterInput(s,true),bs);
        int data=VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_STORAGE_BIT_KHR|VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT;
        clusterStorage=buffer(s,cs.accelerationStructureSize()+clusterStorageAlignment-1L,data,false);
        clusterBottomStorage=buffer(s,bs.accelerationStructureSize()+clusterBottomStorageAlignment-1L,data,false);
        System.out.printf("PRISM_CLAS_PREPARED clusters=%d bottoms=%d capacity=%d CLASBytes=%d BLASBytes=%d%n",
            clusterCount,batches.size(),clusterCapacity,cs.accelerationStructureSize(),bs.accelerationStructureSize());
        return Math.max(cs.buildScratchSize(),bs.buildScratchSize());
    }

    private VkClusterAccelerationStructureInputInfoNV clusterInput(MemoryStack s,boolean bottoms) {
        var info=VkClusterAccelerationStructureInputInfoNV.calloc(s).sType$Default()
            .maxAccelerationStructureCount(bottoms?batches.size():clusterCount)
            .flags(VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR)
            .opType(bottoms?VK_CLUSTER_ACCELERATION_STRUCTURE_OP_TYPE_BUILD_CLUSTERS_BOTTOM_LEVEL_NV:
                VK_CLUSTER_ACCELERATION_STRUCTURE_OP_TYPE_BUILD_TRIANGLE_CLUSTER_NV)
            .opMode(VK_CLUSTER_ACCELERATION_STRUCTURE_OP_MODE_IMPLICIT_DESTINATIONS_NV);
        if(bottoms){
            info.opInput().pClustersBottomLevel(VkClusterAccelerationStructureClustersBottomLevelInputNV.calloc(s)
                .sType$Default().maxTotalClusterCount(clusterCount)
                .maxClusterCountPerAccelerationStructure(maxClustersPerBottom));
        }else{
            info.opInput().pTriangleClusters(VkClusterAccelerationStructureTriangleClusterInputNV.calloc(s).sType$Default()
                .vertexFormat(VK_FORMAT_R32G32B32_SFLOAT).maxGeometryIndexValue(0).maxClusterUniqueGeometryCount(1)
                .maxClusterTriangleCount(clusterCapacity).maxClusterVertexCount(3*clusterCapacity)
                .maxTotalTriangleCount(totalClusterTriangles)
                .maxTotalVertexCount(3*(totalClusterTriangles)).minPositionTruncateBitCount(0));
        }
        return info;
    }

    private void recordClusters(VkCommandBuffer cmd,MemoryStack s,boolean bottom){
        var source=bottom?clusterBottomArgs:clusterArgs;
        var target=bottom?clusterBottomRefs:clusterRefs;
        var data=bottom?clusterBottomStorage:clusterStorage;
        var count=bottom?clusterBottomCountBuffer:clusterCountBuffer;
        int sourceStride=bottom?VkClusterAccelerationStructureBuildClustersBottomLevelInfoNV.SIZEOF:
            VkClusterAccelerationStructureBuildTriangleClusterInfoNV.SIZEOF;
        int alignment=bottom?clusterBottomStorageAlignment:clusterStorageAlignment;
        var command=VkClusterAccelerationStructureCommandsInfoNV.calloc(s).sType$Default().input(clusterInput(s,bottom))
            .dstImplicitData(align(data.address,alignment)).scratchData(scratchAddress).srcInfosCount(count.address);
        command.srcInfosArray().set(source.address,sourceStride,source.size);
        command.dstAddressesArray().set(target.address,8,target.size);
        vkCmdBuildClusterAccelerationStructureIndirectNV(cmd,command);
    }

    private long preparePartitionedTop(MemoryStack s,int input){
        var physical=VkPhysicalDevicePartitionedAccelerationStructurePropertiesNV.calloc(s).sType$Default();
        VK11.vkGetPhysicalDeviceProperties2(device.getPhysicalDevice(),
            VkPhysicalDeviceProperties2.calloc(s).sType$Default().pNext(physical.address()));
        var partitions=new LinkedHashMap<Partition,Integer>();
        var perPartition=new HashMap<Partition,Integer>();
        for(var batch:batches){
            var key=new Partition(Math.floorDiv(batch.section.x,4),Math.floorDiv(batch.section.z,4));
            partitions.computeIfAbsent(key,ignored->partitions.size());
            maxPartitionInstances=Math.max(maxPartitionInstances,perPartition.merge(key,1,Integer::sum));
        }
        partitionCount=partitions.size();
        if(partitionCount>physical.maxPartitionCount())throw new IllegalArgumentException("Too many PTLAS partitions");
        partitionedInstances=buffer(s,(long)batches.size()*VkPartitionedAccelerationStructureWriteInstanceDataNV.SIZEOF,
            input|(clustered?VK_BUFFER_USAGE_TRANSFER_DST_BIT:0),true);
        partitionedCommand=buffer(s,VkBuildPartitionedAccelerationStructureIndirectCommandNV.SIZEOF,
            input|VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT,true);
        partitionedCommandCount=buffer(s,4,input|VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT,true);
        var target=map(s,partitionedInstances);
        try{
            var instances=VkPartitionedAccelerationStructureWriteInstanceDataNV.create(MemoryUtil.memAddress(target),batches.size());
            for(int i=0;i<batches.size();i++){
                var batch=batches.get(i);
                var section=batch.section;
                var dst=instances.get(i);
                var matrix=dst.transform();
                for(int c=0;c<12;c++)matrix.matrix(c,0f);
                matrix.matrix(0,1f).matrix(5,1f).matrix(10,1f)
                    .matrix(3,16f*section.x).matrix(7,16f*section.y).matrix(11,16f*section.z);
                var key=new Partition(Math.floorDiv(section.x,4),Math.floorDiv(section.z,4));
                dst.instanceID(batch.first).instanceMask(section.mask()).instanceContributionToHitGroupIndex(0)
                    .instanceFlags(VK_PARTITIONED_ACCELERATION_STRUCTURE_INSTANCE_FLAG_TRIANGLE_FACING_CULL_DISABLE_BIT_NV
                        | (section.opaque ? VK_PARTITIONED_ACCELERATION_STRUCTURE_INSTANCE_FLAG_FORCE_OPAQUE_BIT_NV : 0))
                    .instanceIndex(i).partitionIndex(partitions.get(key)).accelerationStructure(batch.acceleration==null?0:batch.acceleration.address);
            }
        }finally{vkUnmapMemory(device,partitionedInstances.memory);}
        var commandBytes=map(s,partitionedCommand);
        try{
            var command=VkBuildPartitionedAccelerationStructureIndirectCommandNV.create(MemoryUtil.memAddress(commandBytes));
            command.opType(VK_PARTITIONED_ACCELERATION_STRUCTURE_OP_TYPE_WRITE_INSTANCE_NV).argCount(batches.size());
            command.argData().startAddress(partitionedInstances.address).strideInBytes(VkPartitionedAccelerationStructureWriteInstanceDataNV.SIZEOF);
        }finally{vkUnmapMemory(device,partitionedCommand.memory);}
        var count=map(s,partitionedCommandCount);
        try{count.putInt(1);}finally{vkUnmapMemory(device,partitionedCommandCount.memory);}
        var sizes=VkAccelerationStructureBuildSizesInfoKHR.calloc(s).sType$Default();
        vkGetPartitionedAccelerationStructuresBuildSizesNV(device,partitionedInput(s),sizes);
        partitionedTop=buffer(s,sizes.accelerationStructureSize(),
            VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_STORAGE_BIT_KHR|VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT,false);
        System.out.printf("PRISM_PTLAS_PREPARED partitions=%d maxPerPartition=%d instances=%d bytes=%d%n",
            partitionCount,maxPartitionInstances,batches.size(),sizes.accelerationStructureSize());
        return sizes.buildScratchSize();
    }

    private VkPartitionedAccelerationStructureInstancesInputNV partitionedInput(MemoryStack s){
        return VkPartitionedAccelerationStructureInstancesInputNV.calloc(s).sType$Default()
            .flags(VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR)
            .instanceCount(batches.size()).partitionCount(partitionCount).maxInstancePerPartitionCount(maxPartitionInstances)
            .maxInstanceInGlobalPartitionCount(0);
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

    boolean khrMicromap(){return opacityMicromap!=null;}
    boolean hasMicromap(){return khrMicromap() || extMicromap!=0;}

    private long prepareMicromap(MemoryStack s,int triangleCount,int input,byte[] opacity,
                                 Map<Section,List<Integer>> groups,Map<Section,Integer> mappedCounts){
        var caps=device.getCapabilities();
        boolean ext=caps.VK_EXT_opacity_micromap && caps.vkCmdBuildMicromapsEXT!=0;
        int maxLevel;
        long maxMaps;
        if(ext){
            var props=VkPhysicalDeviceOpacityMicromapPropertiesEXT.calloc(s).sType$Default();
            VK11.vkGetPhysicalDeviceProperties2(device.getPhysicalDevice(),
                VkPhysicalDeviceProperties2.calloc(s).sType$Default().pNext(props.address()));
            maxLevel=props.maxOpacity4StateSubdivisionLevel();
            maxMaps=Integer.MAX_VALUE;
        }else if(caps.VK_KHR_opacity_micromap && caps.VK_KHR_device_address_commands){
            var props=VkPhysicalDeviceOpacityMicromapPropertiesKHR.calloc(s).sType$Default();
            VK11.vkGetPhysicalDeviceProperties2(device.getPhysicalDevice(),
                VkPhysicalDeviceProperties2.calloc(s).sType$Default().pNext(props.address()));
            maxLevel=props.maxOpacity4StateSubdivisionLevel();
            maxMaps=props.maxMicromapTriangles();
        }else{
            System.out.println("PRISM_OMM_DISABLED reason=missing device features");
            return 0;
        }

        // NativeRayData has checked the header, digest, dimensions and indices.
        var blob=ByteBuffer.wrap(opacity).order(ByteOrder.LITTLE_ENDIAN);
        microLevel=blob.getInt(8);
        microCount=blob.getInt(12);
        long layoutBytes=(long)microCount*VkMicromapTriangleKHR.SIZEOF;
        if(microLevel>maxLevel || microCount>maxMaps || layoutBytes>Integer.MAX_VALUE){
            System.out.printf("PRISM_OMM_DISABLED level=%d maxLevel=%d maps=%d maxMaps=%d%n",
                microLevel,maxLevel,microCount,maxMaps);
            return 0;
        }
        var baked=blob.slice(16,4*triangleCount).order(ByteOrder.LITTLE_ENDIAN).asIntBuffer();
        blob.position(16+4*triangleCount);
        microBlockBytes=(1<<(2*microLevel))/4;
        opacityIndices=buffer(s,4L*triangleCount,input,true);
        var indices=map(s,opacityIndices);
        try{
            for(var entry:groups.entrySet()){
                int mapped=0;
                for(int id:entry.getValue()){
                    // Optical sidecars can change a solid or cutout's shadow policy.
                    int index=entry.getKey().glass ? VK_OPACITY_MICROMAP_SPECIAL_INDEX_FULLY_UNKNOWN_OPAQUE_EXT : baked.get(id);
                    indices.putInt(index);
                    if(index>=0)mapped++;
                }
                mappedCounts.put(entry.getKey(),mapped);
            }
        }finally{vkUnmapMemory(device,opacityIndices.memory);}

        int microInput=ext ? VK_BUFFER_USAGE_MICROMAP_BUILD_INPUT_READ_ONLY_BIT_EXT|VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT : input;
        int payloadBytes=blob.remaining();
        microData=buffer(s,Math.addExact(payloadBytes,255),microInput,true);
        microDataAddress=align(microData.address,256);
        microLayout=buffer(s,layoutBytes,microInput,true);
        var payload=map(s,microData);
        try{payload.position((int)(microDataAddress-microData.address));payload.put(blob);}
        finally{vkUnmapMemory(device,microData.memory);}
        var descriptorBytes=map(s,microLayout);
        try{
            // Both APIs use a uint32 byte offset and two uint16 fields.
            var desc=VkMicromapTriangleKHR.create(MemoryUtil.memAddress(descriptorBytes),microCount);
            for(int i=0;i<microCount;i++)desc.get(i).dataOffset(i*microBlockBytes)
                .subdivisionLevel((short)microLevel).format((short)VK_OPACITY_MICROMAP_FORMAT_4_STATE_KHR);
        }finally{vkUnmapMemory(device,microLayout.memory);}
        long bytes;
        if(ext){
            var sizes=VkMicromapBuildSizesInfoEXT.calloc(s).sType$Default();
            vkGetMicromapBuildSizesEXT(device,VK_ACCELERATION_STRUCTURE_BUILD_TYPE_DEVICE_KHR,extBuild(s).get(0),sizes);
            var storage=buffer(s,sizes.micromapSize(),VK_BUFFER_USAGE_MICROMAP_STORAGE_BIT_EXT,false);
            var out=s.mallocLong(1);
            check(vkCreateMicromapEXT(device,VkMicromapCreateInfoEXT.calloc(s).sType$Default()
                .type(VK_MICROMAP_TYPE_OPACITY_MICROMAP_EXT).buffer(storage.handle).size(storage.size),null,out),"create EXT micromap");
            extMicromap=out.get(0);
            bytes=sizes.buildScratchSize();
        }else{
            opacityMicromap=create(s,microGeometry(s),microCount,false);
            bytes=opacityMicromap.scratchBytes;
        }
        System.out.printf("PRISM_RT_OPACITY_MICROMAP api=%s level=%d maps=%d payload=%d%n",
            ext?"EXT":"KHR",microLevel,microCount,payloadBytes);
        return bytes;
    }

    private VkMicromapUsageEXT.Buffer extUsage(MemoryStack s,int count){
        var usage=VkMicromapUsageEXT.calloc(1,s);
        usage.get(0).count(count).subdivisionLevel(microLevel).format(VK_OPACITY_MICROMAP_FORMAT_4_STATE_EXT);
        return usage;
    }

    private VkMicromapBuildInfoEXT.Buffer extBuild(MemoryStack s){
        var build=VkMicromapBuildInfoEXT.calloc(1,s);
        var info=build.get(0).sType$Default().type(VK_MICROMAP_TYPE_OPACITY_MICROMAP_EXT)
            .mode(VK_BUILD_MICROMAP_MODE_BUILD_EXT).flags(VK_BUILD_MICROMAP_PREFER_FAST_TRACE_BIT_EXT)
            .usageCountsCount(1).pUsageCounts(extUsage(s,microCount)).dstMicromap(extMicromap)
            .triangleArrayStride(VkMicromapTriangleEXT.SIZEOF);
        info.data().deviceAddress(microDataAddress);
        info.triangleArray().deviceAddress(microLayout.address);
        info.scratchData().deviceAddress(scratchAddress);
        return build;
    }

    private VkAccelerationStructureGeometryKHR.Buffer microGeometry(MemoryStack s){
        var g=VkAccelerationStructureGeometryKHR.calloc(1,s);
        var usage=VkMicromapUsageKHR.calloc(1,s);
        usage.get(0).count(microCount).subdivisionLevel(microLevel).format(VK_OPACITY_MICROMAP_FORMAT_4_STATE_KHR);
        var data=VkAccelerationStructureGeometryMicromapDataKHR.calloc(s).sType$Default()
            .usageCountsCount(1).pUsageCounts(usage).data(microDataAddress)
            .triangleArray(microLayout.address).triangleArrayStride(VkMicromapTriangleKHR.SIZEOF);
        g.get(0).sType$Default().geometryType(VK_GEOMETRY_TYPE_MICROMAP_KHR).pNext(data.address());
        return g;
    }

    private VkAccelerationStructureGeometryKHR.Buffer triangles(MemoryStack s,int first,int count,int mapped){
        var g=VkAccelerationStructureGeometryKHR.calloc(1,s);
        g.get(0).sType$Default().geometryType(VK_GEOMETRY_TYPE_TRIANGLES_KHR).geometry().triangles()
            .sType$Default().vertexFormat(VK_FORMAT_R32G32B32_SFLOAT).vertexStride(12)
            .maxVertex(3*count-1).indexType(KHRAccelerationStructure.VK_INDEX_TYPE_NONE_KHR)
            .vertexData().deviceAddress(vertices.address+36L*first);
        if(extMicromap!=0 && mapped>0){
            var chain=VkAccelerationStructureTrianglesOpacityMicromapEXT.calloc(s).sType$Default()
                .indexType(VK_INDEX_TYPE_UINT32).indexStride(4).baseTriangle(0).micromap(extMicromap)
                .usageCountsCount(1).pUsageCounts(extUsage(s,mapped));
            chain.indexBuffer().deviceAddress(opacityIndices.address+4L*first);
            g.get(0).geometry().triangles().pNext(chain.address());
        }else if(opacityMicromap!=null && mapped>0){
            var triangles=g.get(0).geometry().triangles();
            triangles.pNext(VkAccelerationStructureTrianglesOpacityMicromapKHR.calloc(s).sType$Default()
                .indexType(VK_INDEX_TYPE_UINT32).indexBuffer(opacityIndices.address+4L*first).indexStride(4)
                .baseTriangle(0).micromap(opacityMicromap.handle).address());
        }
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
            .type(g.get(0).geometryType()==VK_GEOMETRY_TYPE_MICROMAP_KHR?VK_ACCELERATION_STRUCTURE_TYPE_OPACITY_MICROMAP_KHR:
                topLevel?VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_KHR:VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR)
            .mode(VK_BUILD_ACCELERATION_STRUCTURE_MODE_BUILD_KHR)
            .flags(VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR |
                (sizeQueries!=0 && g.get(0).geometryType()==VK_GEOMETRY_TYPE_TRIANGLES_KHR?
                    VK_BUILD_ACCELERATION_STRUCTURE_ALLOW_COMPACTION_BIT_KHR:0)).geometryCount(g.remaining()).pGeometries(g);
    }
    private VkAccelerationStructureBuildSizesInfoKHR buildSizes(MemoryStack s,
            VkAccelerationStructureGeometryKHR.Buffer geometry,int count,boolean topLevel){
        var sizes=VkAccelerationStructureBuildSizesInfoKHR.calloc(s).sType$Default();
        vkGetAccelerationStructureBuildSizesKHR(device,VK_ACCELERATION_STRUCTURE_BUILD_TYPE_DEVICE_KHR,
            info(s,geometry,topLevel),s.ints(count),sizes);
        return sizes;
    }

    private Acceleration create(MemoryStack s,VkAccelerationStructureGeometryKHR.Buffer geometry,int count,boolean topLevel){
        var sizes=buildSizes(s,geometry,count,topLevel);
        int type=topLevel?VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_KHR:VK_ACCELERATION_STRUCTURE_TYPE_OPACITY_MICROMAP_KHR;
        var storage=buffer(s,sizes.accelerationStructureSize(),AS_STORAGE,false);
        var item=bindStructure(s,type,storage,0,storage.size,sizes.buildScratchSize());
        structures.add(item);
        return item;
    }

    // A capture often has many more sections than a device permits separate
    // memory allocations. Store consecutive BLAS together at 256-byte offsets.
    private long prepareBatches(Map<Section,List<Integer>> groups,Map<Section,Integer> mappedCounts,long maxTriangles){
        var sizes=new long[groups.size()];
        int first=0;
        long largest=0;
        for(var entry:groups.entrySet()){
            int count=entry.getValue().size(),mapped=mappedCounts.getOrDefault(entry.getKey(),0);
            if(count>maxTriangles)throw new IllegalArgumentException("Too many BLAS triangles");
            if(!clustered)try(var s=MemoryStack.stackPush()){
                var size=buildSizes(s,triangles(s,first,count,mapped),count,false);
                sizes[batches.size()]=size.accelerationStructureSize();
                largest=Math.max(largest,size.buildScratchSize());
            }
            batches.add(new Batch(first,count,mapped,null,entry.getKey()));
            first+=count;
        }
        if(clustered)return 0;
        long limit=compaction==Compaction.BUILD?Math.min(copyBudget,PAGE_BYTES):PAGE_BYTES;
        for(int start=0;start<sizes.length;){
            int end=start+1;
            long bytes=align(sizes[start],256);
            while(end<sizes.length && bytes+align(sizes[end],256)<=limit)
                bytes+=align(sizes[end++],256);
            var page=allocateBottomPage(start,end,bytes,sizes);
            for(int i=start;i<end;i++)batches.set(i,batches.get(i).withStructure(page.get(i-start)));
            start=end;
        }
        return largest;
    }

    private Acceleration bindStructure(MemoryStack s,int type,Buffer storage,long offset,long bytes,long scratchBytes){
        var out=s.mallocLong(1);
        check(vkCreateAccelerationStructureKHR(device,VkAccelerationStructureCreateInfoKHR.calloc(s).sType$Default()
            .type(type).buffer(storage.handle).offset(offset).size(bytes),null,out),"create AS");
        long handle=out.get(0);
        try{
            boolean bottom=type==VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR;
            long address=bottom?vkGetAccelerationStructureDeviceAddressKHR(device,
                VkAccelerationStructureDeviceAddressInfoKHR.calloc(s).sType$Default().accelerationStructure(handle)):0;
            if(bottom&&address==0)throw new IllegalStateException("BLAS has no address");
            return new Acceleration(handle,address,storage,scratchBytes);
        }catch(RuntimeException | Error failure){
            vkDestroyAccelerationStructureKHR(device,handle,null);
            throw failure;
        }
    }

    private List<Acceleration> allocateBottomPage(int first,int end,long bytes,long[] sizes){
        var page=new ArrayList<Acceleration>(end-first);
        Buffer storage;
        try(var s=MemoryStack.stackPush()){storage=buffer(s,bytes,AS_STORAGE,false);}
        long offset=0;
        try{
            for(int i=first;i<end;i++)try(var s=MemoryStack.stackPush()){
                page.add(bindStructure(s,VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR,storage,offset,sizes[i],0));
                offset+=align(sizes[i],256);
            }
        }catch(RuntimeException | Error failure){
            // No copy commands have been recorded for this page yet.
            for(var item:page)vkDestroyAccelerationStructureKHR(device,item.handle,null);
            releaseBuffer(storage);
            throw failure;
        }
        structures.addAll(page);
        return page;
    }

    private void releaseBuffer(Buffer unused){
        if(unused==null || !buffers.remove(unused))return;
        vkDestroyBuffer(device,unused.handle,null);
        vkFreeMemory(device,unused.memory,null);
    }

    boolean clustered(){return clustered;}
    boolean partitioned(){return partitioned;}
    long descriptor(){return partitioned?partitionedTop.address:top.handle;}
    long primitiveMap(){return remap.handle;}
    long primitiveMapBytes(){return remap.size;}
    // The renderer schedules callbacks on the same fence as the frame's guide images.
    // A query can be read only after its reset and write have both executed.
    void afterSubmission(List<Runnable> disposers){
        if(releaseInputsPending){
            releaseInputsPending=false;
            disposers.add(this::releaseBuildInputs);
        }
        if(compaction==Compaction.BUILD){
            compaction=Compaction.AWAIT_SIZES;
            disposers.add(()->compaction=Compaction.COPY);
        }else if(compaction==Compaction.COPY_RECORDED){
            compaction=Compaction.AWAIT_COPY;
            disposers.add(this::releaseUncompacted);
        }
    }

    private void releaseBuildInputs(){
        // All future intersection and shading data come from the acceleration
        // structures, the primitive remap and the immutable PBM1/MTL1 buffer.
        releaseBuffer(vertices);
        releaseBuffer(microLayout);
        releaseBuffer(microData);
        releaseBuffer(opacityIndices);
        if(clustered){
            releaseBuffer(clusterIndices);
            releaseBuffer(clusterArgs);
            releaseBuffer(clusterCountBuffer);
            releaseBuffer(clusterBottomArgs);
            releaseBuffer(clusterBottomCountBuffer);
            releaseBuffer(clusterRefs);
            releaseBuffer(clusterBottomRefs);
        }
        if(partitioned){
            releaseBuffer(partitionedInstances);
            releaseBuffer(partitionedCommand);
            releaseBuffer(partitionedCommandCount);
        }
        if(compaction==Compaction.DISABLED){
            releaseBuffer(instances);
            releaseBuffer(scratch);
        }
    }

    private void releaseUncompacted(){
        var unused=new HashSet<Buffer>();
        for(var old:retired){
            vkDestroyAccelerationStructureKHR(device,old.handle,null);
            unused.add(old.storage);
        }
        structures.removeAll(retired);
        for(var b:unused)releaseBuffer(b);
        retired.clear();
        if(nextCopy<batches.size()){
            compaction=Compaction.COPY;
            return;
        }
        releaseBuffer(instances);
        releaseBuffer(scratch);
        compactSizes=null;
        compaction=Compaction.DONE;
    }

    private void recordSizes(VkCommandBuffer cmd,MemoryStack s){
        vkCmdResetQueryPool(cmd,sizeQueries,0,batches.size());
        var handles=s.mallocLong(Math.min(batches.size(),128));
        for(int first=0;first<batches.size();first+=handles.capacity()){
            handles.clear();
            for(int i=first;i<batches.size()&&handles.hasRemaining();i++)handles.put(batches.get(i).acceleration.handle);
            vkCmdWriteAccelerationStructuresPropertiesKHR(cmd,handles.flip(),
                VK_QUERY_TYPE_ACCELERATION_STRUCTURE_COMPACTED_SIZE_KHR,sizeQueries,first);
        }
    }

    private void readCompactSizes(){
        var sizes=MemoryUtil.memAllocLong(batches.size());
        try{
            check(vkGetQueryPoolResults(device,sizeQueries,0,batches.size(),sizes,Long.BYTES,VK_QUERY_RESULT_64_BIT),
                "read compacted BLAS sizes");
            compactSizes=new long[batches.size()];
            sizes.get(compactSizes);
            vkDestroyQueryPool(device,sizeQueries,null);
            sizeQueries=0;
        }finally{MemoryUtil.memFree(sizes);}
    }

    private void recordPageCopy(VkCommandBuffer cmd,int first,int end,long bytes){
        // All or none of a page moves. Only after the last traversal of the
        // old TLAS has completed may its source buffer be freed.
        var replacements=allocateBottomPage(first,end,bytes,compactSizes);
        for(int i=first;i<end;i++)try(var s=MemoryStack.stackPush()){
            var batch=batches.get(i);
            var compact=replacements.get(i-first);
            vkCmdCopyAccelerationStructureKHR(cmd,VkCopyAccelerationStructureInfoKHR.calloc(s).sType$Default()
                .src(batch.acceleration.handle).dst(compact.handle).mode(VK_COPY_ACCELERATION_STRUCTURE_MODE_COMPACT_KHR));
            long offset=(long)i*VkAccelerationStructureInstanceKHR.SIZEOF+
                VkAccelerationStructureInstanceKHR.ACCELERATIONSTRUCTUREREFERENCE;
            vkCmdUpdateBuffer(cmd,instances.handle,offset,s.longs(compact.address));
            batches.set(i,batch.withStructure(compact));
            retired.add(batch.acceleration);
        }
    }

    private void recordCompaction(VkCommandBuffer cmd){
        if(compactSizes==null)readCompactSizes();
        try(var s=MemoryStack.stackPush()){
            var sync=VkMemoryBarrier.calloc(1,s);
            sync.get(0).sType$Default().srcAccessMask(VK_ACCESS_MEMORY_READ_BIT|VK_ACCESS_MEMORY_WRITE_BIT)
                .dstAccessMask(VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR|VK_ACCESS_ACCELERATION_STRUCTURE_WRITE_BIT_KHR|
                    VK_ACCESS_TRANSFER_WRITE_BIT);
            vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR|VK_PIPELINE_STAGE_TRANSFER_BIT,0,sync,null,null);
            long saved=0,copied=0;
            while(nextCopy<batches.size()){
                var storage=batches.get(nextCopy).acceleration.storage;
                int end=nextCopy;
                long bytes=0;
                boolean valid=true;
                while(end<batches.size() && batches.get(end).acceleration.storage==storage){
                    long size=compactSizes[end++];
                    if(size<=0 || size>storage.size)valid=false;
                    else bytes+=align(size,256);
                }
                if(valid && bytes<storage.size && bytes<=copyBudget){
                    if(copied+bytes>copyBudget)break;
                    try{
                        recordPageCopy(cmd,nextCopy,end,bytes);
                    }catch(PrimaryCompute.VulkanFailure e){
                        if(e.result!=VK_ERROR_OUT_OF_DEVICE_MEMORY && e.result!=VK_ERROR_TOO_MANY_OBJECTS)throw e;
                        System.out.println("PRISM_BLAS_COMPACT stopped at allocation limit");
                        nextCopy=batches.size();
                        break;
                    }
                    saved+=storage.size-bytes;
                    copied+=bytes;
                }
                nextCopy=end;
            }
            if(!retired.isEmpty()){
                sync.get(0).srcAccessMask(VK_ACCESS_TRANSFER_WRITE_BIT|VK_ACCESS_ACCELERATION_STRUCTURE_WRITE_BIT_KHR)
                    .dstAccessMask(VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR|VK_ACCESS_ACCELERATION_STRUCTURE_WRITE_BIT_KHR);
                vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_TRANSFER_BIT|VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
                    VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,0,sync,null,null);
                recordBuild(cmd,s,instanceGeometry(s),batches.size(),true,top);
                barrier(cmd,s,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR);
            }
            compaction=Compaction.COPY_RECORDED;
            System.out.printf("PRISM_BLAS_COMPACT count=%d storageBytesSaved=%d copiedBytes=%d remaining=%d%n",
                retired.size(),saved,copied,batches.size()-nextCopy);
        }
    }

    void recordScene(VkCommandBuffer cmd){
        if(compaction==Compaction.COPY)recordCompaction(cmd);
        if(recorded)return;
        if(extMicromap!=0){
            try(var s=MemoryStack.stackPush()){
                vkCmdBuildMicromapsEXT(cmd,extBuild(s));
                // The EXT micromap stage has a 64-bit mask. A global dependency
                // covers its writes and scratch reuse on Vulkan 1.2 queues.
                var dependency=VkMemoryBarrier.calloc(1,s);
                dependency.get(0).sType$Default().srcAccessMask(VK_ACCESS_MEMORY_WRITE_BIT)
                    .dstAccessMask(VK_ACCESS_MEMORY_READ_BIT|VK_ACCESS_MEMORY_WRITE_BIT);
                vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                    VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,0,dependency,null,null);
            }
        }else if(opacityMicromap!=null){
            try(var s=MemoryStack.stackPush()){
                recordBuild(cmd,s,microGeometry(s),microCount,false,opacityMicromap);
                barrier(cmd,s,VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
                    VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR|VK_ACCESS_ACCELERATION_STRUCTURE_WRITE_BIT_KHR);
            }
        }
        if(clustered){
            try(var s=MemoryStack.stackPush()){
                recordClusters(cmd,s,false);
                barrier(cmd,s,VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
                    VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR|VK_ACCESS_ACCELERATION_STRUCTURE_WRITE_BIT_KHR|VK_ACCESS_INDIRECT_COMMAND_READ_BIT);
                recordClusters(cmd,s,true);
                barrier(cmd,s,VK_PIPELINE_STAGE_TRANSFER_BIT,VK_ACCESS_TRANSFER_READ_BIT);
                var copies=VkBufferCopy.calloc(Math.min(128,batches.size()),s);
                Buffer instanceTarget=partitioned()?partitionedInstances:instances;
                int instanceStride=partitioned()?VkPartitionedAccelerationStructureWriteInstanceDataNV.SIZEOF:
                    VkAccelerationStructureInstanceKHR.SIZEOF;
                int addressField=partitioned()?VkPartitionedAccelerationStructureWriteInstanceDataNV.ACCELERATIONSTRUCTURE:
                    VkAccelerationStructureInstanceKHR.ACCELERATIONSTRUCTUREREFERENCE;
                for(int start=0;start<batches.size();start+=copies.capacity()){
                    copies.limit(Math.min(copies.capacity(),batches.size()-start));
                    for(int local=0;local<copies.limit();local++){
                        int i=start+local;
                        copies.get(local).srcOffset(8L*i).dstOffset((long)i*instanceStride+addressField).size(8);
                    }
                    vkCmdCopyBuffer(cmd,clusterBottomRefs.handle,instanceTarget.handle,copies);
                }
                var m=VkMemoryBarrier.calloc(1,s);
                m.get(0).sType$Default().srcAccessMask(VK_ACCESS_TRANSFER_WRITE_BIT)
                    .dstAccessMask(VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR);
                vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_TRANSFER_BIT,
                    VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,0,m,null,null);
                System.out.println("PRISM_CLAS_BUILDS_RECORDED");
            }
        }else for(var batch:batches){
            try(var s=MemoryStack.stackPush()){
                recordBuild(cmd,s,triangles(s,batch.first,batch.vertices,batch.mapped),batch.vertices,false,batch.acceleration);
                barrier(cmd,s,VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
                    VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR|VK_ACCESS_ACCELERATION_STRUCTURE_WRITE_BIT_KHR);
            }
        }
        try(var s=MemoryStack.stackPush()){
            if(compaction==Compaction.BUILD)recordSizes(cmd,s);
            if(partitioned()){
                var build=VkBuildPartitionedAccelerationStructureInfoNV.calloc(s).sType$Default().input(partitionedInput(s))
                    .srcAccelerationStructureData(0).dstAccelerationStructureData(partitionedTop.address).scratchData(scratchAddress)
                    .srcInfos(partitionedCommand.address).srcInfosCount(partitionedCommandCount.address);
                vkCmdBuildPartitionedAccelerationStructuresNV(cmd,build);
                System.out.println("PRISM_PTLAS_BUILD_RECORDED");
            }else recordBuild(cmd,s,instanceGeometry(s),batches.size(),true,top);
            int readers=VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT;
            if(PathDispatch.selected().isRayGen() && device.getCapabilities().VK_KHR_ray_tracing_pipeline)
                readers|=KHRRayTracingPipeline.VK_PIPELINE_STAGE_RAY_TRACING_SHADER_BIT_KHR;
            barrier(cmd,s,readers,VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR);
        }
        recorded=true;
        releaseInputsPending=true;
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
        if(sizeQueries!=0)vkDestroyQueryPool(device,sizeQueries,null);
        sizeQueries=0;
        for(int i=structures.size()-1;i>=0;i--)vkDestroyAccelerationStructureKHR(device,structures.get(i).handle,null);
        structures.clear();
        if(extMicromap!=0)vkDestroyMicromapEXT(device,extMicromap,null);
        extMicromap=0;
        for(var b:buffers){vkDestroyBuffer(device,b.handle,null);vkFreeMemory(device,b.memory,null);}
        buffers.clear();
    }
}
