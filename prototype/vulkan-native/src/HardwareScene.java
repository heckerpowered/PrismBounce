package prism.primary;

import java.nio.*;
import java.util.*;
import org.lwjgl.system.*;
import org.lwjgl.vulkan.*;
import static org.lwjgl.vulkan.VK10.*;
import static org.lwjgl.vulkan.VK12.*;
import static org.lwjgl.vulkan.KHRAccelerationStructure.*;
import static org.lwjgl.vulkan.NVPartitionedAccelerationStructure.*;
import static org.lwjgl.vulkan.NVClusterAccelerationStructure.*;
import static org.lwjgl.vulkan.KHROpacityMicromap.*;
import static prism.primary.PrimaryCompute.check;

/** Builds one triangle BLAS per spatial section and an instance TLAS on the render queue. */
final class HardwareScene implements AutoCloseable {
    private record Buffer(long handle,long memory,long size,long address,long allocated) {}
    private record Acceleration(long handle,long address,Buffer storage,long scratchBytes) {}
    private record Section(int x,int y,int z) {}
    private record Batch(int first,int triangles,Acceleration acceleration,Section section) {}
    private record Partition(int x,int z) {}
    private final VkDevice device;
    private final List<Buffer> buffers=new ArrayList<>();
    private final List<Acceleration> structures=new ArrayList<>();
    private final List<Batch> batches=new ArrayList<>();
    private Buffer vertices, remap, instances, scratch;
    private Acceleration top;
    private Buffer partitionedTop, partitionedInstances, partitionedCommand, partitionedCommandCount;
    private int partitionCount,maxPartitionInstances;
    private Map<Partition,Integer> partitionIds;
    private final Map<Integer,Update> streamUpdates=new LinkedHashMap<>();
    private record Update(Buffer input,Buffer command,int[] slots,int added,int evicted,int active,int partitions,String maskHash){}
    private int submittedFrames;
    private final List<Long> updateHostNanos=new ArrayList<>();
    private long replayPlanNanos;
    private final boolean clustered=RayVariants.clustered();
    private Buffer opacityIndices,microData,microLayout;
    private Acceleration opacityMicromap;
    private int microCount,microLevel,microBlockBytes;
    private long microDataAddress;
    private final boolean batchBlas=RayVariants.batchBlas();
    private static final int MAX_KHR_BATCH=48;
    private static final long MAX_KHR_BATCH_SCRATCH=16L<<20;
    private record BuildBatch(int first,int last,long scratchBytes){}
    private final List<BuildBatch> khrBuildBatches=new ArrayList<>();
    private int scratchAlignment;
    private EditReplay edit;
    private Batch editedBatch;
    private Buffer degenerateVertices;
    private long[] editDestinations;
    private record Tile(int x,int y,int z){}
    private record Span(int first,int count){}
    private final Map<Section,List<Integer>> spatialTileCounts=new HashMap<>();
    private final List<Span> clusterSpans=new ArrayList<>();
    private final List<Integer> editClusterSlots=new ArrayList<>();
    private int editedSectionSlot,firstEditedCluster,editedSectionClusterCount,editedClusterTriangles;
    private Buffer newClusterArgs,newClusterCount,newClusterRefs,newClusterStorage;
    private Buffer newBottomArgs,newBottomCount,newBottomRefs,newBottomStorage;
    private Buffer clusterIndices,clusterArgs,clusterRefs,clusterStorage;
    private Buffer clusterBottomArgs,clusterBottomRefs,clusterBottomStorage;
    private Buffer clusterCountBuffer,clusterBottomCountBuffer;
    private int clusterScratchAlignment,clusterStorageAlignment,clusterBottomStorageAlignment;
    private int clusterCount,clusterCapacity,maxClustersPerBottom,totalClusterTriangles;
    private long scratchAddress;
    private boolean recorded;

    static boolean available(VkDevice device) {
        return device.getCapabilities().VK_KHR_acceleration_structure
            && device.getCapabilities().VK_KHR_ray_query;
    }

    HardwareScene(VkDevice device,int[] map,IntBuffer owners,byte[] opacity,byte[] editData) {
        this.device=device;
        try(var s=MemoryStack.stackPush()){
            if(map[2]!=0x314d4250)throw new IllegalArgumentException("Expected PBM1 input");
            int triangleCount=map[4], triangleOffset=Math.addExact(6,Math.multiplyExact(10,map[3]));
            if(triangleCount<1 || triangleCount>=1<<24 ||
                triangleOffset+(long)triangleCount*16>2L+map[0])
                throw new IllegalArgumentException("Invalid PBM1 size or 24-bit instance index");
            edit=EditReplay.read(triangleCount,editData);
            var groups=new LinkedHashMap<Section,List<Integer>>();
            if(owners.remaining()!=3L*triangleCount)
                throw new IllegalArgumentException("Section owner count differs from native mesh");
            var table=owners.duplicate();
            for(int i=0;i<triangleCount;i++){
                var key=new Section(table.get(),table.get(),table.get());
                groups.computeIfAbsent(key,ignored->new ArrayList<>()).add(i);
            }
            if(clustered && edit!=null)orderSpatialGroups(groups,map,triangleOffset);
            var props=VkPhysicalDeviceAccelerationStructurePropertiesKHR.calloc(s).sType$Default();
            VK11.vkGetPhysicalDeviceProperties2(device.getPhysicalDevice(),
                VkPhysicalDeviceProperties2.calloc(s).sType$Default().pNext(props.address()));
            if(groups.size()>props.maxInstanceCount())throw new IllegalArgumentException("Too many TLAS instances");
            int input=VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT_KHR|VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT;
            vertices=buffer(s,36L*triangleCount,input|(edit==null?0:VK_BUFFER_USAGE_TRANSFER_DST_BIT),true);
            remap=buffer(s,4L*triangleCount,VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,true);
            instances=buffer(s,(long)VkAccelerationStructureInstanceKHR.SIZEOF*groups.size(),
                input|(clustered?VK_BUFFER_USAGE_TRANSFER_DST_BIT:0),true);
            long biggest=0;
            if(RayVariants.opacity()){
                if(!device.getCapabilities().VK_KHR_opacity_micromap || !device.getCapabilities().VK_KHR_device_address_commands)
                    throw new IllegalStateException("KHR opacity micromap not enabled on actual logical device");
                if(opacity==null)throw new IllegalStateException("Verified opacity data required");
                var baked=prepareMicromap(s,triangleCount,input,opacity);
                biggest=Math.max(biggest,opacityMicromap.scratchBytes);
                opacityIndices=buffer(s,4L*triangleCount,input,true);
                var opacityData=map(s,opacityIndices);
                try{
                    for(var ids:groups.values())for(int original:ids)opacityData.putInt(baked.get(original));
                }finally{vkUnmapMemory(device,opacityIndices.memory);}
            }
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
                                    boolean editable=edited(section);
                                    var child=clustered?null:create(t,triangles(t,first,indices.size()),indices.size(),false,editable);
                                    if(child!=null)biggest=Math.max(biggest,child.scratchBytes);
                                    var batch=new Batch(first,indices.size(),child,section);
                                    batches.add(batch);
                                    if(editable)editedBatch=batch;
                                    var tr=instance.transform();
                                    for(int i=0;i<12;i++)tr.matrix(i,0f);
                                    tr.matrix(0,1f).matrix(5,1f).matrix(10,1f);
                                    tr.matrix(3,16f*section.x).matrix(7,16f*section.y).matrix(11,16f*section.z);
                                    instance.instanceCustomIndex(first).mask(StreamReplay.active(section.x,section.z,0)?255:0).instanceShaderBindingTableRecordOffset(0)
                                        .flags(VK_GEOMETRY_INSTANCE_TRIANGLE_FACING_CULL_DISABLE_BIT_KHR)
                                        .accelerationStructureReference(child==null?0:child.address);
                                    data.position(data.position()+VkAccelerationStructureInstanceKHR.SIZEOF);
                                    if(data.hasRemaining())instance=VkAccelerationStructureInstanceKHR.create(MemoryUtil.memAddress(data));
                                }
                                first+=indices.size();
                            }
                        } finally { vkUnmapMemory(device,instances.memory); }
                    } finally { vkUnmapMemory(device,remap.memory); }
                } finally { vkUnmapMemory(device,vertices.memory); }
            }
            if(edit!=null)prepareDegenerates(s,map,triangleOffset,groups);
            long topScratch;
            if(clustered){
                biggest=Math.max(biggest,prepareClusters(s,triangleCount,input));
                if(edit!=null)biggest=Math.max(biggest,prepareEditedClusters(s,input));
            }
            if(RayVariants.partitioned()){
                if(!device.getCapabilities().VK_NV_partitioned_acceleration_structure ||
                   device.getCapabilities().vkCmdBuildPartitionedAccelerationStructuresNV==0)
                    throw new IllegalStateException("PTLAS not enabled on game Vulkan device");
                topScratch=preparePartitionedTop(s,input);
            }else{
                top=create(s,instanceGeometry(s),batches.size(),true);
                topScratch=top.scratchBytes;
            }
            if(clustered){
                var capabilities=device.getCapabilities();
                if(!capabilities.VK_NV_cluster_acceleration_structure ||
                   capabilities.vkGetClusterAccelerationStructureBuildSizesNV==0 ||
                   capabilities.vkCmdBuildClusterAccelerationStructureIndirectNV==0)
                    throw new IllegalStateException("CLAS not enabled on game Vulkan device");
                System.out.println("PRISM_CLAS_DEVICE_CAPABILITY_OK feature+procedures enabled");
            }
            if(StreamReplay.ENABLED||edit!=null){
                long start=System.nanoTime();
                prepareMembershipChanges(s,input);
                replayPlanNanos=System.nanoTime()-start;
                System.out.printf("PRISM_TRACE_STREAM_PLAN updates=%d startupPlanMs=%.5f%n",streamUpdates.size(),replayPlanNanos/1e6);
            }
            scratchAlignment=Math.max(props.minAccelerationStructureScratchOffsetAlignment(),clusterScratchAlignment);
            if(batchBlas&&!clustered)biggest=Math.max(biggest,planKhrBuildBatches());
            scratch=buffer(s,Math.max(biggest,topScratch)+scratchAlignment-1L,
                VK_BUFFER_USAGE_STORAGE_BUFFER_BIT|VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT,false);
            scratchAddress=align(scratch.address,scratchAlignment);
            System.out.printf("PRISM_RT_PREPARED BLAS=%d TLAS=1 triangles=%d scratchBytes=%d allocationsBytes=%d ASBytes=%d%n",
                batches.size(),triangleCount,scratch.size,buffers.stream().mapToLong(Buffer::allocated).sum(),
                structures.stream().mapToLong(item->item.storage.allocated).sum());
        } catch(RuntimeException | Error e){close();throw e;}
    }

    private boolean edited(Section section){return edit!=null && edit.belongs(section.x,section.y,section.z);}
    private void prepareDegenerates(MemoryStack s,int[] map,int triOffset,Map<Section,List<Integer>> groups){
        if(editedBatch==null)throw new IllegalStateException("Cannot find exact edited section");
        var indices=groups.get(editedBatch.section);
        degenerateVertices=buffer(s,36L*edit.prim.length,VK_BUFFER_USAGE_TRANSFER_SRC_BIT,true);
        editDestinations=new long[edit.prim.length];
        var out=map(s,degenerateVertices);
        try{
            for(int i=0;i<edit.prim.length;i++){
                int p=edit.prim[i],slot=indices.indexOf(p);
                if(slot<0)throw new IllegalStateException("Deletion escapes its owner");
                editDestinations[i]=36L*(editedBatch.first+slot);
                int at=triOffset+16*p;
                var sec=editedBatch.section;
                float x=Float.intBitsToFloat(map[at])-16f*sec.x;
                float y=Float.intBitsToFloat(map[at+1])-16f*sec.y;
                float z=Float.intBitsToFloat(map[at+2])-16f*sec.z;
                // Finite coincident vertices make a degenerate triangle, not a Vulkan NaN-inactive
                // primitive. UPDATE is legal with a stable primitive count and stable identity.
                for(int n=0;n<3;n++)out.putFloat(x).putFloat(y).putFloat(z);
            }
        }finally{vkUnmapMemory(device,degenerateVertices.memory);}
    }
    private void recordEdit(VkCommandBuffer cmd,int frame){
        try(var s=MemoryStack.stackPush()){
            var mem=VkMemoryBarrier.calloc(1,s);
            mem.get(0).sType$Default().srcAccessMask(VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR)
                .dstAccessMask(VK_ACCESS_TRANSFER_WRITE_BIT);
            vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,VK_PIPELINE_STAGE_TRANSFER_BIT,0,mem,null,null);
            var copies=VkBufferCopy.calloc(editDestinations.length,s);
            for(int i=0;i<editDestinations.length;i++)copies.get(i).srcOffset(i*36L).dstOffset(editDestinations[i]).size(36);
            vkCmdCopyBuffer(cmd,degenerateVertices.handle,vertices.handle,copies);
            mem.get(0).srcAccessMask(VK_ACCESS_TRANSFER_WRITE_BIT).dstAccessMask(VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR);
            vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_TRANSFER_BIT,VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,0,mem,null,null);
            if(clustered){
                recordEditedClusters(cmd,s,frame);
                System.out.printf("PRISM_REAL_EDIT_CLAS frame=%d changedOwners=1 removed=%d changedClusters=%d refitSlots=%d%n",
                    frame+1,edit.prim.length,editClusterSlots.size(),editedClusterTriangles);
                return;
            }
            var batch=editedBatch;
            var g=triangles(s,batch.first,batch.triangles);
            var items=VkAccelerationStructureBuildGeometryInfoKHR.calloc(1,s);
            items.get(0).set(info(s,g,false,true)).mode(VK_BUILD_ACCELERATION_STRUCTURE_MODE_UPDATE_KHR)
                .srcAccelerationStructure(batch.acceleration.handle).dstAccelerationStructure(batch.acceleration.handle)
                .scratchData().deviceAddress(scratchAddress);
            var range=VkAccelerationStructureBuildRangeInfoKHR.calloc(s).primitiveCount(batch.triangles);
            vkCmdBuildAccelerationStructuresKHR(cmd,items,s.pointers(range.address()));
            barrier(cmd,s,VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
                VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR|VK_ACCESS_ACCELERATION_STRUCTURE_WRITE_BIT_KHR);
        }
        System.out.printf("PRISM_REAL_EDIT_KHR_REFIT frame=%d changedOwners=1 removed=%d refitSlots=%d%n",
            frame+1,edit.prim.length,editedBatch.triangles);
    }
    private void orderSpatialGroups(Map<Section,List<Integer>> groups,int[] map,int triangleOffset){
        for(var entry:groups.entrySet()){
            var section=entry.getKey();
            var tiles=new TreeMap<Tile,List<Integer>>(Comparator.comparingInt(Tile::x)
                .thenComparingInt(Tile::y).thenComparingInt(Tile::z));
            for(int id:entry.getValue()){
                int p=triangleOffset+16*id;
                int x=tile(map,p,section.x),y=tile(map,p+1,section.y),z=tile(map,p+2,section.z);
                tiles.computeIfAbsent(new Tile(x,y,z),ignored->new ArrayList<>()).add(id);
            }
            var sorted=new ArrayList<Integer>();
            var sizes=new ArrayList<Integer>();
            for(var ids:tiles.values()){
                ids.sort((a,b)->{
                    for(int n=0;n<9;n++){
                        int r=Integer.compareUnsigned(map[triangleOffset+16*a+n],map[triangleOffset+16*b+n]);
                        if(r!=0)return r;
                    }
                    return Integer.compare(a,b);
                });
                sorted.addAll(ids);
                sizes.add(ids.size());
            }
            spatialTileCounts.put(section,sizes);
            entry.setValue(sorted);
        }
    }
    private static int tile(int[] map,int coord,int origin){
        double p=(Float.intBitsToFloat(map[coord])+Float.intBitsToFloat(map[coord+3])+Float.intBitsToFloat(map[coord+6]))/3.;
        return (int)Math.floor((p-16.*origin)/4.);
    }
    private List<Span> splitBatch(Batch batch){
        var spans=new ArrayList<Span>();
        int first=batch.first;
        for(int tileTriangles:spatialTileCounts.getOrDefault(batch.section,List.of(batch.triangles))){
            for(int i=0;i<tileTriangles;i+=clusterCapacity)
                spans.add(new Span(first+i,Math.min(clusterCapacity,tileTriangles-i)));
            first+=tileTriangles;
        }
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
        for(int j=0;j<batches.size();j++){
            var batch=batches.get(j);
            var slots=splitBatch(batch);
            if(edited(batch.section)){
                editedSectionSlot=j;
                firstEditedCluster=clusterCount;
                editedSectionClusterCount=slots.size();
            }
            clusterSpans.addAll(slots);
            clusterCount+=slots.size();
            maxClustersPerBottom=Math.max(maxClustersPerBottom,slots.size());
        }
        totalClusterTriangles=triangles;
        clusterIndices=indirectBuffer(s,3L*clusterCapacity,input,true);
        clusterArgs=indirectBuffer(s,(long)clusterCount*VkClusterAccelerationStructureBuildTriangleClusterInfoNV.SIZEOF,input,true);
        clusterBottomArgs=indirectBuffer(s,(long)batches.size()*VkClusterAccelerationStructureBuildClustersBottomLevelInfoNV.SIZEOF,input,true);
        clusterCountBuffer=integerBuffer(s,clusterCount,input);
        clusterBottomCountBuffer=integerBuffer(s,batches.size(),input);
        clusterRefs=indirectBuffer(s,8L*clusterCount,input|VK_BUFFER_USAGE_TRANSFER_SRC_BIT
            |(edit==null?0:VK_BUFFER_USAGE_TRANSFER_DST_BIT),false);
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
        return clusterInput(s,bottoms,false);
    }
    private VkClusterAccelerationStructureInputInfoNV clusterInput(MemoryStack s,boolean bottoms,boolean dirty) {
        var info=VkClusterAccelerationStructureInputInfoNV.calloc(s).sType$Default()
            .maxAccelerationStructureCount(bottoms?(dirty?1:batches.size()):(dirty?editClusterSlots.size():clusterCount))
            .flags(VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR)
            .opType(bottoms?VK_CLUSTER_ACCELERATION_STRUCTURE_OP_TYPE_BUILD_CLUSTERS_BOTTOM_LEVEL_NV:
                VK_CLUSTER_ACCELERATION_STRUCTURE_OP_TYPE_BUILD_TRIANGLE_CLUSTER_NV)
            .opMode(VK_CLUSTER_ACCELERATION_STRUCTURE_OP_MODE_IMPLICIT_DESTINATIONS_NV);
        if(bottoms){
            info.opInput().pClustersBottomLevel(VkClusterAccelerationStructureClustersBottomLevelInputNV.calloc(s)
                .sType$Default().maxTotalClusterCount(dirty?editedSectionClusterCount:clusterCount)
                .maxClusterCountPerAccelerationStructure(dirty?editedSectionClusterCount:maxClustersPerBottom));
        }else{
            info.opInput().pTriangleClusters(VkClusterAccelerationStructureTriangleClusterInputNV.calloc(s).sType$Default()
                .vertexFormat(VK_FORMAT_R32G32B32_SFLOAT).maxGeometryIndexValue(0).maxClusterUniqueGeometryCount(1)
                .maxClusterTriangleCount(clusterCapacity).maxClusterVertexCount(3*clusterCapacity)
                .maxTotalTriangleCount(dirty?editedClusterTriangles:totalClusterTriangles)
                .maxTotalVertexCount(3*(dirty?editedClusterTriangles:totalClusterTriangles)).minPositionTruncateBitCount(0));
        }
        return info;
    }

    private void recordClusters(VkCommandBuffer cmd,MemoryStack s,boolean bottom){
        recordClusters(cmd,s,bottom,false);
    }
    private void recordClusters(VkCommandBuffer cmd,MemoryStack s,boolean bottom,boolean dirty){
        var source=bottom?(dirty?newBottomArgs:clusterBottomArgs):(dirty?newClusterArgs:clusterArgs);
        var target=bottom?(dirty?newBottomRefs:clusterBottomRefs):(dirty?newClusterRefs:clusterRefs);
        var data=bottom?(dirty?newBottomStorage:clusterBottomStorage):(dirty?newClusterStorage:clusterStorage);
        var count=bottom?(dirty?newBottomCount:clusterBottomCountBuffer):(dirty?newClusterCount:clusterCountBuffer);
        int sourceStride=bottom?VkClusterAccelerationStructureBuildClustersBottomLevelInfoNV.SIZEOF:
            VkClusterAccelerationStructureBuildTriangleClusterInfoNV.SIZEOF;
        int alignment=bottom?clusterBottomStorageAlignment:clusterStorageAlignment;
        var command=VkClusterAccelerationStructureCommandsInfoNV.calloc(s).sType$Default().input(clusterInput(s,bottom,dirty))
            .dstImplicitData(align(data.address,alignment)).scratchData(scratchAddress).srcInfosCount(count.address);
        command.srcInfosArray().set(source.address,sourceStride,source.size);
        command.dstAddressesArray().set(target.address,8,target.size);
        vkCmdBuildClusterAccelerationStructureIndirectNV(cmd,command);
    }

    private long prepareEditedClusters(MemoryStack s,int input){
        for(int i=firstEditedCluster;i<firstEditedCluster+editedSectionClusterCount;i++){
            var span=clusterSpans.get(i);
            boolean dirty=false;
            for(long bytes:editDestinations){
                long index=bytes/36;
                if(index>=span.first&&index<span.first+span.count){dirty=true;break;}
            }
            if(dirty){editClusterSlots.add(i);editedClusterTriangles+=span.count;}
        }
        if(editClusterSlots.isEmpty())throw new IllegalStateException("No CLAS groups own the native edit");
        int changedCount=editClusterSlots.size();
        newClusterArgs=indirectBuffer(s,(long)changedCount*VkClusterAccelerationStructureBuildTriangleClusterInfoNV.SIZEOF,input,true);
        newBottomArgs=indirectBuffer(s,VkClusterAccelerationStructureBuildClustersBottomLevelInfoNV.SIZEOF,input,true);
        newClusterCount=integerBuffer(s,changedCount,input);
        newBottomCount=integerBuffer(s,1,input);
        newClusterRefs=indirectBuffer(s,8L*changedCount,input|VK_BUFFER_USAGE_TRANSFER_SRC_BIT,false);
        newBottomRefs=indirectBuffer(s,8,input|VK_BUFFER_USAGE_TRANSFER_SRC_BIT,false);
        var data=map(s,newClusterArgs);
        try{
            MemoryUtil.memSet(MemoryUtil.memAddress(data),0,data.remaining());
            var clusters=VkClusterAccelerationStructureBuildTriangleClusterInfoNV.create(MemoryUtil.memAddress(data),changedCount);
            for(int i=0;i<changedCount;i++)writeCluster(clusters.get(i),clusterSpans.get(editClusterSlots.get(i)));
        }finally{vkUnmapMemory(device,newClusterArgs.memory);}
        data=map(s,newBottomArgs);
        try{
            MemoryUtil.memSet(MemoryUtil.memAddress(data),0,data.remaining());
            VkClusterAccelerationStructureBuildClustersBottomLevelInfoNV.create(MemoryUtil.memAddress(data))
                .clusterReferencesCount(editedSectionClusterCount).clusterReferencesStride(8)
                .clusterReferences(clusterRefs.address+8L*firstEditedCluster);
        }finally{vkUnmapMemory(device,newBottomArgs.memory);}
        var ms=VkAccelerationStructureBuildSizesInfoKHR.calloc(s).sType$Default();
        var bs=VkAccelerationStructureBuildSizesInfoKHR.calloc(s).sType$Default();
        vkGetClusterAccelerationStructureBuildSizesNV(device,clusterInput(s,false,true),ms);
        vkGetClusterAccelerationStructureBuildSizesNV(device,clusterInput(s,true,true),bs);
        int storage=VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_STORAGE_BIT_KHR|VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT;
        newClusterStorage=buffer(s,ms.accelerationStructureSize()+clusterStorageAlignment-1L,storage,false);
        newBottomStorage=buffer(s,bs.accelerationStructureSize()+clusterBottomStorageAlignment-1L,storage,false);
        System.out.printf("PRISM_REAL_EDIT_CLAS_PREPARED dirtyClusters=%d retainedOwnerClusters=%d changedSlots=%d%n",
            changedCount,editedSectionClusterCount-changedCount,editedClusterTriangles);
        return Math.max(ms.buildScratchSize(),bs.buildScratchSize());
    }

    private void recordEditedClusters(VkCommandBuffer cmd,MemoryStack s,int frame){
        recordClusters(cmd,s,false,true);
        barrier(cmd,s,VK_PIPELINE_STAGE_TRANSFER_BIT,VK_ACCESS_TRANSFER_READ_BIT);
        var refs=VkBufferCopy.calloc(editClusterSlots.size(),s);
        for(int i=0;i<editClusterSlots.size();i++)refs.get(i).srcOffset(8L*i).dstOffset(8L*editClusterSlots.get(i)).size(8);
        vkCmdCopyBuffer(cmd,newClusterRefs.handle,clusterRefs.handle,refs);
        transferToBuild(cmd,s);
        recordClusters(cmd,s,true,true);
        barrier(cmd,s,VK_PIPELINE_STAGE_TRANSFER_BIT,VK_ACCESS_TRANSFER_READ_BIT);
        int stride=partitioned()?VkPartitionedAccelerationStructureWriteInstanceDataNV.SIZEOF:VkAccelerationStructureInstanceKHR.SIZEOF;
        int offset=partitioned()?VkPartitionedAccelerationStructureWriteInstanceDataNV.ACCELERATIONSTRUCTURE:
            VkAccelerationStructureInstanceKHR.ACCELERATIONSTRUCTUREREFERENCE;
        for(var event:streamUpdates.entrySet())if(event.getKey()>=frame){
            var update=event.getValue();
            for(int i=0;i<update.slots.length;i++)if(update.slots[i]==editedSectionSlot){
                var copy=VkBufferCopy.calloc(1,s);
                copy.get(0).srcOffset(0).dstOffset((long)i*stride+offset).size(8);
                vkCmdCopyBuffer(cmd,newBottomRefs.handle,update.input.handle,copy);
            }
        }
        transferToBuild(cmd,s);
    }
    private static void transferToBuild(VkCommandBuffer cmd,MemoryStack s){
        var m=VkMemoryBarrier.calloc(1,s);
        m.get(0).sType$Default().srcAccessMask(VK_ACCESS_TRANSFER_WRITE_BIT)
            .dstAccessMask(VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR|VK_ACCESS_ACCELERATION_STRUCTURE_WRITE_BIT_KHR|VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_INDIRECT_COMMAND_READ_BIT);
        vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_TRANSFER_BIT,VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,0,m,null,null);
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
        partitionIds=partitions;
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
                dst.instanceID(batch.first).instanceMask(StreamReplay.active(section.x,section.z,0)?255:0).instanceContributionToHitGroupIndex(0)
                    .instanceFlags(VK_PARTITIONED_ACCELERATION_STRUCTURE_INSTANCE_FLAG_TRIANGLE_FACING_CULL_DISABLE_BIT_NV)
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
        return Math.max(sizes.buildScratchSize(),(StreamReplay.ENABLED||edit!=null)?sizes.updateScratchSize():0);
    }

    private VkPartitionedAccelerationStructureInstancesInputNV partitionedInput(MemoryStack s){
        return VkPartitionedAccelerationStructureInstancesInputNV.calloc(s).sType$Default()
            .flags(VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR
                |((StreamReplay.ENABLED||edit!=null)?VK_BUILD_ACCELERATION_STRUCTURE_ALLOW_UPDATE_BIT_KHR:0))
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
    private java.nio.IntBuffer prepareMicromap(MemoryStack s,int triangleCount,int input,byte[] opacity) {
        var blob=ByteBuffer.wrap(opacity).order(ByteOrder.LITTLE_ENDIAN);
        if(blob.remaining()<16)throw new IllegalArgumentException("Truncated opacity data");
        if(blob.getInt()!=0x314f4250 || blob.getInt()!=triangleCount)
            throw new IllegalStateException("Micromap-to-native mesh count mismatch");
        microLevel=blob.getInt();microCount=blob.getInt();
        var props=VkPhysicalDeviceOpacityMicromapPropertiesKHR.calloc(s).sType$Default();
        VK11.vkGetPhysicalDeviceProperties2(device.getPhysicalDevice(),
            VkPhysicalDeviceProperties2.calloc(s).sType$Default().pNext(props.address()));
        if(microCount<=0 || microLevel<1 || microLevel>Math.min(8,props.maxOpacity4StateSubdivisionLevel()))
            throw new IllegalStateException("Micromap bake level/count unsupported");
        microBlockBytes=(1<<(2*microLevel))/4;
        long payloadBytes=(long)microBlockBytes*microCount;
        int indexBytes=4*triangleCount;
        if(blob.remaining()!=indexBytes+payloadBytes)throw new IllegalStateException("Micromap bake size invalid");
        var baked=blob.slice(blob.position(),indexBytes).order(ByteOrder.LITTLE_ENDIAN).asIntBuffer();
        for(int i=0;i<triangleCount;i++)
            if(baked.get(i)<-4||baked.get(i)>=microCount)throw new IllegalStateException("Invalid micromap index");
        blob.position(blob.position()+indexBytes);
        microData=buffer(s,payloadBytes+255,input,true);
        microDataAddress=(microData.address+255)&-256L;
        microLayout=buffer(s,(long)microCount*VkMicromapTriangleKHR.SIZEOF,input,true);
        var payload=map(s,microData);
        try{payload.position((int)(microDataAddress-microData.address));payload.put(blob);}
        finally{vkUnmapMemory(device,microData.memory);}
        var descriptorBytes=map(s,microLayout);
        try{
            var desc=VkMicromapTriangleKHR.create(MemoryUtil.memAddress(descriptorBytes),microCount);
            for(int i=0;i<microCount;i++)desc.get(i).dataOffset(i*microBlockBytes)
                .subdivisionLevel((short)microLevel).format((short)VK_OPACITY_MICROMAP_FORMAT_4_STATE_KHR);
        }finally{vkUnmapMemory(device,microLayout.memory);}
        opacityMicromap=create(s,microGeometry(s),microCount,false);
        System.out.printf("PRISM_RT_OPACITY_MICROMAP level=%d maps=%d payload=%d%n",microLevel,microCount,payloadBytes);
        return baked;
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

    private VkAccelerationStructureGeometryKHR.Buffer triangles(MemoryStack s,int first,int count){
        var g=VkAccelerationStructureGeometryKHR.calloc(1,s);
        g.get(0).sType$Default().geometryType(VK_GEOMETRY_TYPE_TRIANGLES_KHR).geometry().triangles()
            .sType$Default().vertexFormat(VK_FORMAT_R32G32B32_SFLOAT).vertexStride(12)
            .maxVertex(3*count-1).indexType(KHRAccelerationStructure.VK_INDEX_TYPE_NONE_KHR)
            .vertexData().deviceAddress(vertices.address+36L*first);
        if(opacityIndices!=null){
            var triangles=g.get(0).geometry().triangles();
            triangles.pNext(VkAccelerationStructureTrianglesOpacityMicromapKHR.calloc(s).sType$Default()
                .indexType(VK_INDEX_TYPE_UINT32).indexBuffer(opacityIndices.address+4L*first).indexStride(4)
                .baseTriangle(0).micromap(opacityMicromap.handle).address());
        }
        return g;
    }
    private VkAccelerationStructureGeometryKHR.Buffer instanceGeometry(MemoryStack s){
        return instanceGeometry(s,instances);
    }
    private VkAccelerationStructureGeometryKHR.Buffer instanceGeometry(MemoryStack s,Buffer input){
        var g=VkAccelerationStructureGeometryKHR.calloc(1,s);
        g.get(0).sType$Default().geometryType(VK_GEOMETRY_TYPE_INSTANCES_KHR).geometry().instances()
            .sType$Default().arrayOfPointers(false).data().deviceAddress(input.address);
        return g;
    }
    private VkAccelerationStructureBuildGeometryInfoKHR info(MemoryStack s,VkAccelerationStructureGeometryKHR.Buffer g,boolean topLevel){
        return info(s,g,topLevel,false);
    }
    private VkAccelerationStructureBuildGeometryInfoKHR info(MemoryStack s,VkAccelerationStructureGeometryKHR.Buffer g,boolean topLevel,boolean editable){
        return VkAccelerationStructureBuildGeometryInfoKHR.calloc(s).sType$Default()
            .type(g.get(g.position()).geometryType()==VK_GEOMETRY_TYPE_MICROMAP_KHR?VK_ACCELERATION_STRUCTURE_TYPE_OPACITY_MICROMAP_KHR:
                topLevel?VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_KHR:VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR)
            .mode(VK_BUILD_ACCELERATION_STRUCTURE_MODE_BUILD_KHR)
            .flags(VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR
                |(((StreamReplay.ENABLED||edit!=null)&&topLevel || editable)?VK_BUILD_ACCELERATION_STRUCTURE_ALLOW_UPDATE_BIT_KHR:0)).geometryCount(g.remaining()).pGeometries(g);
    }
    private Acceleration create(MemoryStack s,VkAccelerationStructureGeometryKHR.Buffer g,int count,boolean topLevel){
        return create(s,g,count,topLevel,false);
    }
    private Acceleration create(MemoryStack s,VkAccelerationStructureGeometryKHR.Buffer g,int count,boolean topLevel,boolean editable){
        var sizes=VkAccelerationStructureBuildSizesInfoKHR.calloc(s).sType$Default();
        var build=info(s,g,topLevel,editable);
        vkGetAccelerationStructureBuildSizesKHR(device,VK_ACCELERATION_STRUCTURE_BUILD_TYPE_DEVICE_KHR,build,s.ints(count),sizes);
        var backing=buffer(s,sizes.accelerationStructureSize(),
            VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_STORAGE_BIT_KHR|VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT,false);
        var out=s.mallocLong(1);
        check(vkCreateAccelerationStructureKHR(device,VkAccelerationStructureCreateInfoKHR.calloc(s).sType$Default()
            .type(build.type()).buffer(backing.handle).size(sizes.accelerationStructureSize()),null,out),"create AS");
        long handle=out.get(0);
        boolean addressed=build.type()==VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR;
        long address=!addressed?0:vkGetAccelerationStructureDeviceAddressKHR(device,
            VkAccelerationStructureDeviceAddressInfoKHR.calloc(s).sType$Default().accelerationStructure(handle));
        var item=new Acceleration(handle,address,backing,
            Math.max(sizes.buildScratchSize(),((StreamReplay.ENABLED||edit!=null)&&topLevel || editable)?sizes.updateScratchSize():0));
        structures.add(item);
        if(addressed&&address==0)throw new IllegalStateException("BLAS has no address");
        return item;
    }

    boolean partitioned(){return partitionedTop!=null;}
    boolean clustered(){return clustered;}
    boolean opacity(){return opacityMicromap!=null;}
    long descriptor(){return partitioned()?partitionedTop.address:top.handle;}
    long primitiveMap(){return remap.handle;}
    long primitiveMapBytes(){return remap.size;}
    long allocatedBytes(){return buffers.stream().mapToLong(Buffer::allocated).sum();}
    boolean needsBuild(){return !recorded || willUpdate();}
    boolean willUpdate(){return (edit!=null&&submittedFrames==EditReplay.FRAME)||streamUpdates.containsKey(submittedFrames);}
    void recordOnce(VkCommandBuffer cmd){
        int frame=submittedFrames++;
        if(recorded){
            if(edit!=null&&frame==EditReplay.FRAME) recordEdit(cmd,frame);
            if(streamUpdates.containsKey(frame))recordUpdate(cmd,frame,streamUpdates.get(frame));
            return;
        }
        if(opacityMicromap!=null){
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
                var copies=VkBufferCopy.calloc(batches.size(),s);
                Buffer instanceTarget=partitioned()?partitionedInstances:instances;
                int instanceStride=partitioned()?VkPartitionedAccelerationStructureWriteInstanceDataNV.SIZEOF:
                    VkAccelerationStructureInstanceKHR.SIZEOF;
                int addressField=partitioned()?VkPartitionedAccelerationStructureWriteInstanceDataNV.ACCELERATIONSTRUCTURE:
                    VkAccelerationStructureInstanceKHR.ACCELERATIONSTRUCTUREREFERENCE;
                for(int i=0;i<batches.size();i++)copies.get(i).srcOffset(8L*i)
                    .dstOffset((long)i*instanceStride+addressField).size(8);
                vkCmdCopyBuffer(cmd,clusterBottomRefs.handle,instanceTarget.handle,copies);
                for(var update:streamUpdates.values()){
                    try(var u=MemoryStack.stackPush()){
                        var refs=VkBufferCopy.calloc(update.slots.length,u);
                        for(int n=0;n<update.slots.length;n++)refs.get(n).srcOffset(8L*update.slots[n])
                            .dstOffset((long)n*instanceStride+addressField).size(8);
                        vkCmdCopyBuffer(cmd,clusterBottomRefs.handle,update.input.handle,refs);
                    }
                }
                var m=VkMemoryBarrier.calloc(1,s);
                m.get(0).sType$Default().srcAccessMask(VK_ACCESS_TRANSFER_WRITE_BIT)
                    .dstAccessMask(VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR);
                vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_TRANSFER_BIT,
                    VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,0,m,null,null);
                System.out.println("PRISM_CLAS_BUILDS_RECORDED");
            }
        }else if(batchBlas){
            for(var group:khrBuildBatches)recordKhrBuildBatch(cmd,group);
            System.out.printf("PRISM_KHR_BATCHED_BUILD_RECORDED batches=%d%n",khrBuildBatches.size());
        }else for(var batch:batches){
            try(var s=MemoryStack.stackPush()){
                recordBuild(cmd,s,triangles(s,batch.first,batch.triangles),batch.triangles,false,batch.acceleration,edited(batch.section));
                barrier(cmd,s,VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
                    VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR|VK_ACCESS_ACCELERATION_STRUCTURE_WRITE_BIT_KHR);
            }
        }
        try(var s=MemoryStack.stackPush()){
            if(partitioned()){
                var build=VkBuildPartitionedAccelerationStructureInfoNV.calloc(s).sType$Default().input(partitionedInput(s))
                    .srcAccelerationStructureData(0).dstAccelerationStructureData(partitionedTop.address).scratchData(scratchAddress)
                    .srcInfos(partitionedCommand.address).srcInfosCount(partitionedCommandCount.address);
                vkCmdBuildPartitionedAccelerationStructuresNV(cmd,build);
                System.out.println("PRISM_PTLAS_BUILD_RECORDED");
            }else recordBuild(cmd,s,instanceGeometry(s),batches.size(),true,top);
            barrier(cmd,s, PathDispatch.selected().isRayGen()?KHRRayTracingPipeline.VK_PIPELINE_STAGE_RAY_TRACING_SHADER_BIT_KHR:VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR);
        }
        recorded=true;
        System.out.println("PRISM_RT_BUILDS_RECORDED");
    }
    private void prepareMembershipChanges(MemoryStack s,int input){
        for(int frame=1;frame<StreamReplay.COUNT;frame++){
            var changed=new ArrayList<Integer>();
            var dirty=new HashSet<Partition>();
            var sha=new java.util.zip.CRC32();
            int added=0,evicted=0,active=0;
            for(int i=0;i<batches.size();i++){
                var section=batches.get(i).section;
                boolean before=StreamReplay.active(section.x,section.z,frame-1);
                boolean after=StreamReplay.active(section.x,section.z,frame);
                sha.update(after?1:0);
                if(after)active++;
                boolean changedOwner=frame==EditReplay.FRAME&&edited(section);
                if(before==after&&!changedOwner)continue;
                changed.add(i);
                dirty.add(new Partition(Math.floorDiv(section.x,4),Math.floorDiv(section.z,4)));
                if(before!=after){if(after)added++;else evicted++;}
            }
            if(changed.isEmpty())continue;
            try(var local=MemoryStack.stackPush()){
                int changeCount=partitioned()?changed.size():batches.size();
                int stride=partitioned()?VkPartitionedAccelerationStructureWriteInstanceDataNV.SIZEOF:VkAccelerationStructureInstanceKHR.SIZEOF;
                var records=buffer(local,(long)changeCount*stride,input|(clustered?VK_BUFFER_USAGE_TRANSFER_DST_BIT:0),true);
                var slots=new int[changeCount];
                for(int slot=0;slot<changeCount;slot++)slots[slot]=partitioned()?changed.get(slot):slot;
                var recordBytes=map(local,records);
                try{
                    MemoryUtil.memSet(MemoryUtil.memAddress(recordBytes),0,recordBytes.remaining());
                    if(partitioned()){
                        var out=VkPartitionedAccelerationStructureWriteInstanceDataNV.create(MemoryUtil.memAddress(recordBytes),changeCount);
                        for(int i=0;i<changeCount;i++){
                            int index=changed.get(i);
                            var batch=batches.get(index);
                            var section=batch.section;
                            var dst=out.get(i);
                            setTransform(dst.transform(),section);
                            int partition=partitionIds.get(new Partition(Math.floorDiv(section.x,4),Math.floorDiv(section.z,4)));
                            dst.instanceIndex(index).partitionIndex(partition).instanceID(batch.first)
                                .instanceMask(StreamReplay.active(section.x,section.z,frame)?255:0)
                                .instanceFlags(VK_PARTITIONED_ACCELERATION_STRUCTURE_INSTANCE_FLAG_TRIANGLE_FACING_CULL_DISABLE_BIT_NV)
                                .instanceContributionToHitGroupIndex(0).accelerationStructure(batch.acceleration==null?0:batch.acceleration.address);
                        }
                    }else{
                        var out=VkAccelerationStructureInstanceKHR.create(MemoryUtil.memAddress(recordBytes),changeCount);
                        for(int i=0;i<changeCount;i++){
                            var batch=batches.get(i);
                            var section=batch.section;
                            var dst=out.get(i);
                            setTransform(dst.transform(),section);
                            dst.instanceCustomIndex(batch.first).mask(StreamReplay.active(section.x,section.z,frame)?255:0)
                                .instanceShaderBindingTableRecordOffset(0)
                                .flags(VK_GEOMETRY_INSTANCE_TRIANGLE_FACING_CULL_DISABLE_BIT_KHR)
                                .accelerationStructureReference(batch.acceleration==null?0:batch.acceleration.address);
                        }
                    }
                }finally{vkUnmapMemory(device,records.memory);}
                Buffer command=null;
                if(partitioned()){
                    command=buffer(local,VkBuildPartitionedAccelerationStructureIndirectCommandNV.SIZEOF,
                        input|VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT,true);
                    var b=map(local,command);
                    try{
                        var op=VkBuildPartitionedAccelerationStructureIndirectCommandNV.create(MemoryUtil.memAddress(b));
                        op.opType(VK_PARTITIONED_ACCELERATION_STRUCTURE_OP_TYPE_WRITE_INSTANCE_NV).argCount(changeCount);
                        op.argData().startAddress(records.address).strideInBytes(stride);
                    }finally{vkUnmapMemory(device,command.memory);}
                }
                streamUpdates.put(frame,new Update(records,command,slots,added,evicted,active,dirty.size(),Long.toUnsignedString(sha.getValue(),16)));
            }
        }
    }
    private static void setTransform(VkTransformMatrixKHR tr,Section section){
        for(int c=0;c<12;c++)tr.matrix(c,0);
        tr.matrix(0,1).matrix(5,1).matrix(10,1)
            .matrix(3,16f*section.x).matrix(7,16f*section.y).matrix(11,16f*section.z);
    }
    private void recordUpdate(VkCommandBuffer cmd,int frame,Update update){
        long start=System.nanoTime();
        try(var s=MemoryStack.stackPush()){
            var b=VkMemoryBarrier.calloc(1,s);
            b.get(0).sType$Default().srcAccessMask(VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR)
                .dstAccessMask(VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR|VK_ACCESS_ACCELERATION_STRUCTURE_WRITE_BIT_KHR);
            vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,0,b,null,null);
            if(partitioned()){
                var build=VkBuildPartitionedAccelerationStructureInfoNV.calloc(s).sType$Default().input(partitionedInput(s))
                    .srcAccelerationStructureData(partitionedTop.address).dstAccelerationStructureData(partitionedTop.address)
                    .scratchData(scratchAddress).srcInfos(update.command.address).srcInfosCount(partitionedCommandCount.address);
                vkCmdBuildPartitionedAccelerationStructuresNV(cmd,build);
            }else{
                var g=instanceGeometry(s,update.input);
                var builds=VkAccelerationStructureBuildGeometryInfoKHR.calloc(1,s);
                builds.get(0).set(info(s,g,true)).mode(VK_BUILD_ACCELERATION_STRUCTURE_MODE_UPDATE_KHR)
                    .srcAccelerationStructure(top.handle).dstAccelerationStructure(top.handle).scratchData().deviceAddress(scratchAddress);
                var range=VkAccelerationStructureBuildRangeInfoKHR.calloc(s).primitiveCount(batches.size());
                vkCmdBuildAccelerationStructuresKHR(cmd,builds,s.pointers(range.address()));
            }
            barrier(cmd,s, PathDispatch.selected().isRayGen()?KHRRayTracingPipeline.VK_PIPELINE_STAGE_RAY_TRACING_SHADER_BIT_KHR:VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR);
        }
        updateHostNanos.add(System.nanoTime()-start);
        System.out.printf("PRISM_TRACE_STREAM_EVENT frame=%d added=%d evicted=%d active=%d dirtyPartitions=%d maskHash=%s%n",
            frame+1,update.added,update.evicted,update.active,update.partitions,update.maskHash);
    }
    List<Long> updateHostNanos(){return List.copyOf(updateHostNanos);}
    private long planKhrBuildBatches(){
        int start=0;
        long size=0,max=0;
        for(int i=0;i<batches.size();i++){
            long need=align(batches.get(i).acceleration.scratchBytes,scratchAlignment);
            if(i>start && (i-start>=MAX_KHR_BATCH||size+need>MAX_KHR_BATCH_SCRATCH)){
                khrBuildBatches.add(new BuildBatch(start,i,size));
                max=Math.max(max,size);
                start=i;
                size=0;
            }
            size+=need;
        }
        khrBuildBatches.add(new BuildBatch(start,batches.size(),size));
        return Math.max(max,size);
    }
    private void recordKhrBuildBatch(VkCommandBuffer cmd,BuildBatch group){
        try(var s=MemoryStack.stackPush()){
            int count=group.last-group.first;
            var infos=VkAccelerationStructureBuildGeometryInfoKHR.calloc(count,s);
            var ranges=s.mallocPointer(count);
            long offset=0;
            for(int i=0;i<count;i++){
                var batch=batches.get(group.first+i);
                var geometry=triangles(s,batch.first,batch.triangles);
                var item=infos.get(i).set(info(s,geometry,false,edited(batch.section))).dstAccelerationStructure(batch.acceleration.handle);
                item.scratchData().deviceAddress(scratchAddress+offset);
                offset+=align(batch.acceleration.scratchBytes,scratchAlignment);
                var range=VkAccelerationStructureBuildRangeInfoKHR.calloc(s).primitiveCount(batch.triangles);
                ranges.put(i,range.address());
            }
            if(offset!=group.scratchBytes)throw new IllegalStateException("KHR scratch tiling mismatch");
            vkCmdBuildAccelerationStructuresKHR(cmd,infos,ranges);
            barrier(cmd,s,VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
                VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR|VK_ACCESS_ACCELERATION_STRUCTURE_WRITE_BIT_KHR);
        }
    }
    private void recordBuild(VkCommandBuffer cmd,MemoryStack s,VkAccelerationStructureGeometryKHR.Buffer geometry,int count,boolean topLevel,Acceleration target){
        recordBuild(cmd,s,geometry,count,topLevel,target,false);
    }
    private void recordBuild(VkCommandBuffer cmd,MemoryStack s,VkAccelerationStructureGeometryKHR.Buffer geometry,int count,boolean topLevel,Acceleration target,boolean editable){
        var builds=VkAccelerationStructureBuildGeometryInfoKHR.calloc(1,s);
        builds.get(0).set(info(s,geometry,topLevel,editable)).dstAccelerationStructure(target.handle).scratchData().deviceAddress(scratchAddress);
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
