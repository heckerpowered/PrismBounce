package prism.primary;

import java.nio.*;
import org.lwjgl.PointerBuffer;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import org.lwjgl.vulkan.*;
import org.joml.Vector3fc;
import static org.lwjgl.vulkan.VK10.*;
import static org.lwjgl.vulkan.KHRAccelerationStructure.*;
import static org.lwjgl.vulkan.KHRRayTracingPipeline.*;
import static org.lwjgl.vulkan.NVPartitionedAccelerationStructure.*;
import static org.lwjgl.util.shaderc.Shaderc.*;

final class PrimaryCompute implements AutoCloseable {
    private final VkDevice device;
    private final HardwareScene hardware;
    private final boolean contacts;
    private final java.util.ArrayList<Runnable> handles=new java.util.ArrayList<>();
    private final java.util.ArrayList<Long> memoryHandles=new java.util.ArrayList<>();
    private final int width,height;
    private final long image,imageMemory,view,voxels,layout,pipelineLayout,pipeline,pool,set,probe,probeMemory;
    private boolean first=true;
    private int writeBank;
    private HistoryView historyView;

    // Async RR alternates two renderers. Each bank must compare against
    // its own preceding dispatch, which can precede the last display frame.
    private record HistoryView(float x,float y,float z,float fov,float fx,float fy,float fz,
                               float rx,float ry,float rz,float ux,float uy,float uz,int samples,
                               float cloud,float drift,float sky,CelestialLighting celestial) {
        // Compare the actual camera basis and quantized illumination sent to
        // the shader. Only sample jitter and the random stream may change.
        boolean canAccumulateWith(HistoryView old){
            return old!=null && x==old.x && y==old.y && z==old.z && fov==old.fov &&
                fx==old.fx && fy==old.fy && fz==old.fz &&
                rx==old.rx && ry==old.ry && rz==old.rz && ux==old.ux && uy==old.uy && uz==old.uz &&
                samples==old.samples && cloud==old.cloud && drift==old.drift && sky==old.sky &&
                celestial.phaseCode()==old.celestial.phaseCode() && celestial.packedAngles()==old.celestial.packedAngles();
        }

        String resetReason(HistoryView old){
            if(old==null)return "initial";
            float dx=x-old.x,dy=y-old.y,dz=z-old.z;
            if(dx*dx+dy*dy+dz*dz>256 || fx*old.fx+fy*old.fy+fz*old.fz<.5f ||
                    fov>2*old.fov || old.fov>2*fov)return "camera-cut";
            if(Math.abs(cloud-old.cloud)>.125f || Math.abs(drift-old.drift)>8 || sky!=old.sky)return "sky-change";
            return celestial.resetReason(old.celestial);
        }
    }
    private final ReservoirLayout reservoirs;
    private final long history;
    private final boolean pathMedia, densityGrid, accumulate;
    private final int layerBits;
    private long cameraMedia;
    private final TransportPasses transport;
    private SharcCache sharc;
    private final int[] imageFamilies;
    private final PathDispatch dispatch;
    private final int shaderStage,pipelineStage,bindPoint;
    private RayGenDispatch rayGen;
    private record Guide(long image,long memory,long view,int format,int bytesPerPixel){}
    private final Guide[] guide;
    private final VcmPass photo;
    private final GpuLightTree lightTree;
    private final byte[] cameraSnapshot=new byte[128];
    private static final int PROBE_BYTES=3*144*8*4;

    PrimaryCompute(VkDevice device,int width,int height,int[] map,HardwareScene hardware,boolean contacts,PathDispatch dispatch,boolean writeGuides) throws Exception {
        this(device,width,height,map,hardware,contacts,dispatch,new int[0],0,writeGuides);
    }

    PrimaryCompute(VkDevice device,int width,int height,int[] map,HardwareScene hardware,boolean contacts,PathDispatch dispatch,int[] imageFamilies) throws Exception {
        this(device,width,height,map,hardware,contacts,dispatch,imageFamilies,0,true);
    }

    /** Photo pipelines borrow this immutable scene on its original queue. */
    PrimaryCompute photograph(int width,int height,int[] scene) throws Exception {
        return new PrimaryCompute(device,width,height,scene,hardware,contacts,PathDispatch.Compute,imageFamilies,voxels,false);
    }

    private PrimaryCompute(VkDevice device,int width,int height,int[] map,HardwareScene hardware,boolean contacts,
                           PathDispatch dispatch,int[] imageFamilies,long borrowedScene,boolean writeGuides) throws Exception {
        boolean capturing=borrowedScene!=0;
        int glass=map[map.length-4];
        pathMedia=TransportSettings.PATH_MEDIA && map[glass]>0;
        densityGrid=pathMedia && TransportMedia.hasDensity(map);
        layerBits=pathMedia?TransportMedia.layerBits(map):0;
        int guideCount=TransportSettings.REALTIME && !(TransportSettings.OPTICAL_MOTION && pathMedia)?5:6;
        guide=new Guide[writeGuides?guideCount:0];
        this.imageFamilies=imageFamilies.clone();
        this.device=device; this.width=width; this.height=height;
        this.hardware=hardware;this.contacts=contacts;this.dispatch=dispatch;
        this.shaderStage=VK_SHADER_STAGE_COMPUTE_BIT|(dispatch.isRayGen()?VK_SHADER_STAGE_RAYGEN_BIT_KHR:0);
        this.pipelineStage=VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT|(dispatch.isRayGen()?VK_PIPELINE_STAGE_RAY_TRACING_SHADER_BIT_KHR:0);
        this.bindPoint=dispatch.isRayGen()?VK_PIPELINE_BIND_POINT_RAY_TRACING_KHR:VK_PIPELINE_BIND_POINT_COMPUTE;
        try(var s=MemoryStack.stackPush()) {
            int asIndex=3+guide.length;
            int historyIndex=asIndex+(hardware==null?0:2);
            LongBuffer out=s.mallocLong(1);
            var img=VkImageCreateInfo.calloc(s).sType$Default().imageType(VK_IMAGE_TYPE_2D).format(VK_FORMAT_R8G8B8A8_UNORM)
                .mipLevels(1).arrayLayers(1).samples(VK_SAMPLE_COUNT_1_BIT).tiling(VK_IMAGE_TILING_OPTIMAL)
                .usage(VK_IMAGE_USAGE_STORAGE_BIT|VK_IMAGE_USAGE_TRANSFER_SRC_BIT).sharingMode(VK_SHARING_MODE_EXCLUSIVE).initialLayout(VK_IMAGE_LAYOUT_UNDEFINED);
            share(img,s);
            img.extent().set(width,height,1);
            check(vkCreateImage(device,img,null,out),"image");
            image=out.get(0);
            handles.add(()->vkDestroyImage(device,image,null));
            var req=VkMemoryRequirements.calloc(s);
            vkGetImageMemoryRequirements(device,image,req);
            imageMemory=allocate(s,req,VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
            check(vkBindImageMemory(device,image,imageMemory,0),"image memory bind");
            var iv=VkImageViewCreateInfo.calloc(s).sType$Default().image(image).viewType(VK_IMAGE_VIEW_TYPE_2D).format(VK_FORMAT_R8G8B8A8_UNORM);
            iv.subresourceRange().set(VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1);
            check(vkCreateImageView(device,iv,null,out),"output image view");
            view=out.get(0);
            handles.add(()->vkDestroyImageView(device,view,null));
            if(writeGuides){
                guide[0]=newGuide(s,VK_FORMAT_R16G16B16A16_SFLOAT,8);
                guide[1]=newGuide(s,VK_FORMAT_R16G16B16A16_SFLOAT,8);
                guide[2]=newGuide(s,VK_FORMAT_R16G16B16A16_SFLOAT,8);
                guide[3]=newGuide(s,VK_FORMAT_R16G16B16A16_SFLOAT,8);
                guide[4]=newGuide(s,VK_FORMAT_R32_SFLOAT,4);
                if(guide.length>5)guide[5]=newGuide(s,VK_FORMAT_R16G16_SFLOAT,4);
            }
            var deviceProps = VkPhysicalDeviceProperties.calloc(s);
            vkGetPhysicalDeviceProperties(device.getPhysicalDevice(),deviceProps);
            long bytes=map.length*4L;
            if(bytes>Integer.toUnsignedLong(deviceProps.limits().maxStorageBufferRange()))
                throw new IllegalArgumentException("Scene including lighting and far terrain exceeds maxStorageBufferRange");
            if(capturing){
                voxels=borrowedScene;
            }else{
                check(vkCreateBuffer(device,VkBufferCreateInfo.calloc(s).sType$Default().size(bytes)
                    .usage(VK_BUFFER_USAGE_STORAGE_BUFFER_BIT).sharingMode(VK_SHARING_MODE_EXCLUSIVE),null,out),"terrain buffer");
                voxels=out.get(0);
                handles.add(()->vkDestroyBuffer(device,voxels,null));
                vkGetBufferMemoryRequirements(device,voxels,req);
                long voxelMemory=allocate(s,req,VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT|VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
                check(vkBindBufferMemory(device,voxels,voxelMemory,0),"terrain bind");
                PointerBuffer address=s.mallocPointer(1);
                check(vkMapMemory(device,voxelMemory,0,bytes,0,address),"terrain map");
                MemoryUtil.memIntBuffer(address.get(0),map.length).put(map);
                vkUnmapMemory(device,voxelMemory);
            }
            check(vkCreateBuffer(device,VkBufferCreateInfo.calloc(s).sType$Default().size(PROBE_BYTES)
                .usage(VK_BUFFER_USAGE_STORAGE_BUFFER_BIT).sharingMode(VK_SHARING_MODE_EXCLUSIVE),null,out),"probe buffer");
            probe=out.get(0);
            handles.add(()->vkDestroyBuffer(device,probe,null));
            vkGetBufferMemoryRequirements(device,probe,req);
            probeMemory=allocate(s,req,VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT|VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
            check(vkBindBufferMemory(device,probe,probeMemory,0),"probe bind");
            int emission = 2 + map[0] + map[1];
            long maxRange=Integer.toUnsignedLong(deviceProps.limits().maxStorageBufferRange());
            // One extra uvec4 at the end of binding 11 belongs to the current
            // camera. It must never alias the two history banks or spatial data.
            int mediumBytes=pathMedia ? 16 : 0;
            reservoirs = capturing ? new ReservoirLayout(ReservoirLayout.Mode.INDEPENDENT,0,16)
                : ReservoirLayout.choose(width,height,maxRange-mediumBytes,map);
            String sdk = capturing || TransportSettings.VOLUME_WALK ? null : SharcSources.load(device);
            photo=capturing ? new VcmPass(width,height,maxRange,TransportTables.hasSubsurface(map),this::storageBuffer) : null;
            transport = reservoirs.combined() ? new TransportPasses(device,width,height,reservoirs,map[emission+3],maxRange,this::storageBuffer) : null;
            var extra=photo!=null?photo.storage():transport!=null?transport.storage():java.util.List.<TransportPasses.Storage>of();
            int cacheIndex=historyIndex+1+extra.size();
            int storageCount=cacheIndex-(1+guide.length)-(hardware==null?0:1);
            int storageLimit=Math.min(deviceProps.limits().maxPerStageDescriptorStorageBuffers(),
                deviceProps.limits().maxDescriptorSetStorageBuffers());
            if(storageCount>storageLimit)
                throw new IllegalArgumentException("Too many storage buffers for the selected transport profile");
            if(sdk!=null && storageCount==storageLimit){
                System.out.println("PRISM_SHARC_DISABLED reason=descriptor-limit");
                sdk=null;
            }
            int bindingCount=cacheIndex+(sdk==null?0:1);
            if(sdk!=null)storageCount++;
            boolean wantsAccumulation=!capturing && !writeGuides && TransportSettings.ACCUMULATE;
            long accumulationBytes=wantsAccumulation?reservoirs.accumulationBytes(width,height,maxRange-mediumBytes):0;
            accumulate=accumulationBytes>0;
            if(wantsAccumulation)
                System.out.printf("PRISM_ACCUMULATION enabled=%b bytes=%d%s%n",accumulate,accumulationBytes,
                    accumulate?"":" reason=history-budget-or-device-range");
            long historyBytes=reservoirs.bytes()+accumulationBytes+mediumBytes;
            int historyUsage=VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
            if(reservoirs.guided())historyUsage|=VK_BUFFER_USAGE_TRANSFER_DST_BIT;
            check(vkCreateBuffer(device,VkBufferCreateInfo.calloc(s).sType$Default().size(historyBytes)
                .usage(historyUsage).sharingMode(VK_SHARING_MODE_EXCLUSIVE),null,out),"reservoir buffer");
            history=out.get(0);
            handles.add(()->vkDestroyBuffer(device,history,null));
            vkGetBufferMemoryRequirements(device,history,req);
            long historyMemory=allocate(s,req,VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
            check(vkBindBufferMemory(device,history,historyMemory,0),"reservoir memory");
            int asDescriptorType=hardware!=null&&hardware.partitioned()?VK_DESCRIPTOR_TYPE_PARTITIONED_ACCELERATION_STRUCTURE_NV:
                VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR;
            var bindings=VkDescriptorSetLayoutBinding.calloc(bindingCount,s);
            bindings.get(0).binding(0).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(1).stageFlags(shaderStage);
            bindings.get(1).binding(1).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(1).stageFlags(shaderStage);
            bindings.get(2).binding(2).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(1).stageFlags(shaderStage);
            for(int i=0;i<guide.length;i++)bindings.get(i+3).binding(i+3).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(1).stageFlags(shaderStage);
            if(hardware!=null){
                bindings.get(asIndex).binding(9).descriptorType(asDescriptorType).descriptorCount(1).stageFlags(shaderStage);
                bindings.get(asIndex+1).binding(10).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(1).stageFlags(shaderStage);
            }
            bindings.get(historyIndex).binding(11).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
                .descriptorCount(1).stageFlags(shaderStage);
            for(int i=0;i<extra.size();i++)bindings.get(historyIndex+1+i).binding(extra.get(i).binding())
                .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(1).stageFlags(shaderStage);
            if(sdk!=null)bindings.get(cacheIndex).binding(SharcSources.ADDRESS_BINDING)
                .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(1).stageFlags(shaderStage);
            check(vkCreateDescriptorSetLayout(device,VkDescriptorSetLayoutCreateInfo.calloc(s).sType$Default().pBindings(bindings),null,out),"descriptor layout");
            layout=out.get(0);
            handles.add(()->vkDestroyDescriptorSetLayout(device,layout,null));
            var push=VkPushConstantRange.calloc(1,s);
            push.get(0).stageFlags(shaderStage).offset(0).size(128);
            check(vkCreatePipelineLayout(device,VkPipelineLayoutCreateInfo.calloc(s).sType$Default()
                .pSetLayouts(s.longs(layout)).pPushConstantRanges(push),null,out),"pipeline layout");
            pipelineLayout=out.get(0);
            handles.add(()->vkDestroyPipelineLayout(device,pipelineLayout,null));
            lightTree=!capturing && TransportSettings.GPU_LIGHT_TREE && map[emission+3]>0 ?
                new GpuLightTree(map[emission+3],this::computePass) : null;
            pipeline=compileWithOptionalCache(s,sdk);
            if(rayGen!=null)handles.add(rayGen::close);
            else handles.add(()->vkDestroyPipeline(device,pipeline,null));
            var sizes=VkDescriptorPoolSize.calloc(hardware==null?2:3,s);
            sizes.get(0).type(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(1+guide.length);
            sizes.get(1).type(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(storageCount);
            if(hardware!=null)sizes.get(2).type(asDescriptorType).descriptorCount(1);
            check(vkCreateDescriptorPool(device,VkDescriptorPoolCreateInfo.calloc(s).sType$Default()
                .maxSets(1).pPoolSizes(sizes),null,out),"descriptor pool");
            pool=out.get(0);
            handles.add(()->vkDestroyDescriptorPool(device,pool,null));
            check(vkAllocateDescriptorSets(device,VkDescriptorSetAllocateInfo.calloc(s).sType$Default()
                .descriptorPool(pool).pSetLayouts(s.longs(layout)),out),"descriptor set");
            set=out.get(0);
            var texture=VkDescriptorImageInfo.calloc(1,s);
            texture.get(0).imageView(view).imageLayout(VK_IMAGE_LAYOUT_GENERAL);
            var buffer=VkDescriptorBufferInfo.calloc(1,s);
            buffer.get(0).buffer(voxels).offset(0).range(bytes);
            var probeInfo=VkDescriptorBufferInfo.calloc(1,s);probeInfo.get(0).buffer(probe).offset(0).range(PROBE_BYTES);
            var writes=VkWriteDescriptorSet.calloc(cacheIndex+(sharc==null?0:1),s);
            writes.get(0).sType$Default().dstSet(set).dstBinding(0).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(1).pImageInfo(texture);
            writes.get(1).sType$Default().dstSet(set).dstBinding(1).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(1).pBufferInfo(buffer);
            writes.get(2).sType$Default().dstSet(set).dstBinding(2).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(1).pBufferInfo(probeInfo);
            for(int i=0;i<guide.length;i++){
                var g=VkDescriptorImageInfo.calloc(1,s);
                g.get(0).imageView(guide[i].view()).imageLayout(VK_IMAGE_LAYOUT_GENERAL);
                writes.get(i+3).sType$Default().dstSet(set).dstBinding(i+3).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(1).pImageInfo(g);
            }
            if(hardware!=null){
                long acceleration=hardware.partitioned()
                    ?VkWriteDescriptorSetPartitionedAccelerationStructureNV.calloc(s).sType$Default()
                        .pAccelerationStructures(s.longs(hardware.descriptor())).address()
                    :VkWriteDescriptorSetAccelerationStructureKHR.calloc(s).sType$Default()
                        .pAccelerationStructures(s.longs(hardware.descriptor())).address();
                writes.get(asIndex).sType$Default().dstSet(set).dstBinding(9).descriptorType(asDescriptorType)
                    .descriptorCount(1).pNext(acceleration);
                var primitiveMap=VkDescriptorBufferInfo.calloc(1,s);
                primitiveMap.get(0).buffer(hardware.primitiveMap()).offset(0).range(hardware.primitiveMapBytes());
                writes.get(asIndex+1).sType$Default().dstSet(set).dstBinding(10).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
                    .descriptorCount(1).pBufferInfo(primitiveMap);
            }
            var historyInfo=VkDescriptorBufferInfo.calloc(1,s);
            historyInfo.get(0).buffer(history).offset(0).range(historyBytes);
            writes.get(historyIndex).sType$Default().dstSet(set).dstBinding(11)
                .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(1).pBufferInfo(historyInfo);
            for(int i=0;i<extra.size();i++){
                var storage=extra.get(i);
                var info=VkDescriptorBufferInfo.calloc(1,s);
                info.get(0).buffer(storage.buffer()).offset(0).range(storage.bytes());
                writes.get(historyIndex+1+i).sType$Default().dstSet(set).dstBinding(storage.binding())
                    .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(1).pBufferInfo(info);
            }
            if(sharc!=null)sharc.writeAddressDescriptor(s,writes.get(cacheIndex),set);
            vkUpdateDescriptorSets(device,writes,null);
            if(!capturing)System.out.printf("PRISM_RESTIR mode=%s tile=%d historyBytes=%d%n", reservoirs.mode(), reservoirs.tileSize(), historyBytes);
            if(!capturing && pathMedia)
                System.out.printf("PRISM_MEDIA layerBits=%d capacity=%d densityGrid=%b%n",layerBits,1+3*(32/layerBits),densityGrid);
        }catch(Exception | Error failure){
            close();
            throw failure;
        }
    }

    private void share(VkImageCreateInfo info,MemoryStack s){
        if(imageFamilies.length==2)info.sharingMode(VK_SHARING_MODE_CONCURRENT).pQueueFamilyIndices(s.ints(imageFamilies));
    }

    private Guide newGuide(MemoryStack s,int format,int stride) {
        var out=s.mallocLong(1);
        var info=VkImageCreateInfo.calloc(s).sType$Default().imageType(VK_IMAGE_TYPE_2D).format(format)
            .mipLevels(1).arrayLayers(1).samples(VK_SAMPLE_COUNT_1_BIT).tiling(VK_IMAGE_TILING_OPTIMAL)
            .usage(VK_IMAGE_USAGE_STORAGE_BIT|VK_IMAGE_USAGE_TRANSFER_SRC_BIT|VK_IMAGE_USAGE_SAMPLED_BIT)
            .sharingMode(VK_SHARING_MODE_EXCLUSIVE).initialLayout(VK_IMAGE_LAYOUT_UNDEFINED);
        share(info,s);
        info.extent().set(width,height,1);
        check(vkCreateImage(device,info,null,out),"guide image");
        long imageHandle=out.get(0);
        handles.add(()->vkDestroyImage(device,imageHandle,null));
        var req=VkMemoryRequirements.calloc(s);
        vkGetImageMemoryRequirements(device,imageHandle,req);
        long memory=allocate(s,req,VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
        check(vkBindImageMemory(device,imageHandle,memory,0),"guide image bind");
        var viewInfo=VkImageViewCreateInfo.calloc(s).sType$Default().image(imageHandle).viewType(VK_IMAGE_VIEW_TYPE_2D).format(format);
        viewInfo.subresourceRange().set(VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1);
        check(vkCreateImageView(device,viewInfo,null,out),"guide image view");
        long viewHandle=out.get(0);
        handles.add(()->vkDestroyImageView(device,viewHandle,null));
        return new Guide(imageHandle,memory,viewHandle,format,stride);
    }

    private long allocate(MemoryStack s,VkMemoryRequirements req,int properties) {
        var memory=VkPhysicalDeviceMemoryProperties.calloc(s);
        vkGetPhysicalDeviceMemoryProperties(device.getPhysicalDevice(),memory);
        for(int i=0;i<memory.memoryTypeCount();i++){
            if(((req.memoryTypeBits()>>>i)&1)==0 || (memory.memoryTypes(i).propertyFlags() & properties)!=properties)continue;
            var out=s.mallocLong(1);
            check(vkAllocateMemory(device,VkMemoryAllocateInfo.calloc(s).sType$Default().allocationSize(req.size()).memoryTypeIndex(i),null,out),"allocate");
            long handle=out.get(0);
            memoryHandles.add(handle);
            return handle;
        }
        throw new IllegalStateException("No Vulkan memory type");
    }

    private long storageBuffer(long bytes,int usage){
        try(var s=MemoryStack.stackPush()){
            var out=s.mallocLong(1);
            check(vkCreateBuffer(device,VkBufferCreateInfo.calloc(s).sType$Default().size(bytes)
                .usage(usage).sharingMode(VK_SHARING_MODE_EXCLUSIVE),null,out),"transport buffer");
            long handle=out.get(0);
            handles.add(()->vkDestroyBuffer(device,handle,null));
            var req=VkMemoryRequirements.calloc(s);
            vkGetBufferMemoryRequirements(device,handle,req);
            long memory=allocate(s,req,VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
            check(vkBindBufferMemory(device,handle,memory,0),"transport memory");
            return handle;
        }
    }

    private long computePass(String source,String name){
        try(var s=MemoryStack.stackPush()){
            long handle=compileModule(s,source,name,true,false);
            handles.add(()->vkDestroyPipeline(device,handle,null));
            return handle;
        }
    }

    private long compileWithOptionalCache(MemoryStack s,String sdk) throws Exception {
        if(sdk==null)return compile(s,null);
        // This attempt owns only the cache and pipelines created after the
        // checkpoint. No commands have been submitted. The second set of
        // shaders has no static reference to the reserved cache binding.
        int checkpoint=handles.size();
        try(var attempt=MemoryStack.stackPush()){
            return compile(attempt,sdk);
        }catch(Exception failure){
            if(failure instanceof VulkanFailure vk && vk.result==VK_ERROR_DEVICE_LOST)throw failure;
            releaseHandlesAfter(checkpoint);
            sharc=null;
            System.out.printf("PRISM_SHARC_DISABLED reason=pipeline-or-allocation detail=%s%n",failure.getMessage());
            try {
                return compile(s,null);
            }catch(Exception retry){
                retry.addSuppressed(failure);
                throw retry;
            }
        }
    }

    private long compile(MemoryStack s,String sdk) throws Exception {
        final String source;
        try(var input=PrimaryCompute.class.getResourceAsStream("/prism-primary.comp")){
            if(input==null)throw new IllegalStateException("Missing path tracing kernel");
            String kernel=new String(input.readAllBytes(),java.nio.charset.StandardCharsets.UTF_8);
            if(pathMedia)kernel=kernel.replace("#version 450","#version 450\n#define PRISM_MEDIA 1\n#define PRISM_LAYER_BITS "+layerBits);
            if(densityGrid)kernel=kernel.replace("#version 450","#version 450\n#define PRISM_DENSITY_GRID 1");
            if(accumulate)
                kernel=kernel.replace("#version 450","#version 450\n#define PRISM_ACCUMULATION_BASE "+(reservoirs.bytes()/16)+"u");
            if(hasOpticalMotion())
                kernel=kernel.replace("#version 450","#version 450\n#define PRISM_OPTICAL_MOTION 1");
            if(guide.length==0)kernel=kernel.replace("#version 450","#version 450\n#define PRISM_NATIVE_OUTPUT_ONLY 1");
            source=hardware!=null && hardware.khrMicromap()
                ?kernel.replace("#version 450","#version 450\n#define PRISM_KHR_OMM 1"):kernel;
        }
        String active=dispatch.shaderSource(source,hardware!=null,contacts,hardware!=null&&hardware.clustered());
        String compute=dispatch.isRayGen()?PathDispatch.Compute.shaderSource(source,true,contacts,hardware.clustered()):active;
        if(pathMedia){
            int start=compute.indexOf('\n')+1;
            cameraMedia=computePass(compute.substring(0,start)+"#define PASS_CAMERA_MEDIA 1\n"+compute.substring(start),
                "camera-media.comp");
        }
        if(photo!=null){
            String camera=photo.compile(compute,this::computePass);
            return compileModule(s,camera,"f2-camera.comp",true,false);
        }
        if(sdk!=null){
            var programs=SharcSources.assemble(compute,sdk);
            sharc=new SharcCache(device,programs,this::computePass);
            handles.add(sharc::close);
            active=SharcSources.query(active,sdk);
        }
        if(transport!=null){
            transport.compile(compute,sdk,this::computePass);
            active=transport.specialize(active,"PASS_SHADE");
        }else if(!reservoirs.definitions().isEmpty()){
            int start=active.indexOf('\n')+1;
            active=active.substring(0,start)+reservoirs.definitions()+active.substring(start);
        }
        String name=dispatch.isRayGen()?"prism-primary.rgen":"prism-primary.comp";
        return compileModule(s,active,name,hardware!=null||transport!=null||sdk!=null,dispatch.isRayGen());
    }

    private long compileModule(MemoryStack s,String source,String name,boolean vulkan12,boolean rayGeneration) {
        var out=s.mallocLong(1);
        long compiler=shaderc_compiler_initialize();
        if(compiler==0)throw new IllegalStateException("No shaderc");
        long result=0,options=0;
        try {
            if(vulkan12){
                options=shaderc_compile_options_initialize();
                if(options==0)throw new IllegalStateException("No shaderc options");
                shaderc_compile_options_set_target_env(options,shaderc_target_env_vulkan,shaderc_env_version_vulkan_1_2);
            }
            var sourceBytes=MemoryUtil.memUTF8(source,false);
            try {
                result=shaderc_compile_into_spv(compiler,sourceBytes,rayGeneration?shaderc_raygen_shader:shaderc_compute_shader,s.UTF8(name),s.UTF8("main"),options);
            } finally {
                MemoryUtil.memFree(sourceBytes);
            }
            if(result==0 || shaderc_result_get_compilation_status(result)!=shaderc_compilation_status_success)
                throw new IllegalStateException(result==0?"No shader result":shaderc_result_get_error_message(result));
            check(vkCreateShaderModule(device,VkShaderModuleCreateInfo.calloc(s).sType$Default().pCode(shaderc_result_get_bytes(result)),null,out),"shader module");
            long module=out.get(0);
            try {
                if(rayGeneration){
                    rayGen=new RayGenDispatch(device,pipelineLayout,module,width,height);
                    return rayGen.pipeline();
                }
                var pipes=VkComputePipelineCreateInfo.calloc(1,s);
                pipes.get(0).sType$Default().layout(pipelineLayout).basePipelineIndex(-1).stage()
                    .sType$Default().stage(VK_SHADER_STAGE_COMPUTE_BIT).module(module).pName(s.UTF8("main"));
                check(vkCreateComputePipelines(device,0,pipes,null,out),"path compute pipeline");
                return out.get(0);
            } finally {vkDestroyShaderModule(device,module,null);}
        } finally {if(result!=0)shaderc_result_release(result);if(options!=0)shaderc_compile_options_release(options);shaderc_compiler_release(compiler);}
    }

    boolean record(VkCommandBuffer cmd,long destination,float x,float y,float z,float halfFov,
                Vector3fc forward,Vector3fc right,Vector3fc up,float px,float py,float pz,float prevFov,Vector3fc prevForward,int index,float near,float far,float cloudBase,float drift,int seed,int samples,float skyScale,CelestialLighting celestial) {
        boolean reset=recordTrace(cmd,x,y,z,halfFov,forward,right,up,px,py,pz,prevFov,prevForward,index,near,far,
            cloudBase,drift,seed,samples,skyScale,celestial);
        copyToMain(cmd,destination);
        return reset;
    }

    boolean recordTrace(VkCommandBuffer cmd,float x,float y,float z,float halfFov,Vector3fc forward,Vector3fc right,Vector3fc up,
        float px,float py,float pz,float prevFov,Vector3fc prevForward,int index,float near,float far,float cloudBase,float drift,int seed,int samples,float skyScale,CelestialLighting celestial){
        try(var s=MemoryStack.stackPush()){
            if(hardware!=null)hardware.recordScene(cmd);
            if(first && lightTree!=null)lightTree.record(cmd,set,pipelineLayout,shaderStage,pipelineStage);
            var start=VkImageMemoryBarrier.calloc(1+guide.length,s);
            for(int i=0;i<=guide.length;i++){
                start.get(i).sType$Default().srcQueueFamilyIndex(VK_QUEUE_FAMILY_IGNORED).dstQueueFamilyIndex(VK_QUEUE_FAMILY_IGNORED)
                    .image(i==0?image:guide[i-1].image()).oldLayout(first?VK_IMAGE_LAYOUT_UNDEFINED:VK_IMAGE_LAYOUT_GENERAL).newLayout(VK_IMAGE_LAYOUT_GENERAL)
                    .srcAccessMask(first?0:VK_ACCESS_MEMORY_READ_BIT|VK_ACCESS_MEMORY_WRITE_BIT).dstAccessMask(VK_ACCESS_SHADER_WRITE_BIT)
                    .subresourceRange().set(VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1);
            }
            vkCmdPipelineBarrier(cmd,first?VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT:VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                pipelineStage,0,null,null,start);
            // Banks belong to this dispatch stream, including in alternating async slots.
            var current=new HistoryView(x,y,z,halfFov,forward.x(),forward.y(),forward.z(),
                right.x(),right.y(),right.z(),up.x(),up.y(),up.z(),samples,cloudBase,drift,skyScale,celestial);
            boolean retainRadiance=accumulate && current.canAccumulateWith(historyView);
            String reset=current.resetReason(historyView);
            if(reset!=null && (historyView==null || celestial.phase()!=historyView.celestial.phase()))
                System.out.printf("PRISM_CELESTIAL mode=%s phase=%s sunRadians=%.4f moonRadians=%.4f%n",
                    celestial.phase()==null?"fixed":"world",celestial.phase()==null?"none":celestial.phase().getSerializedName(),
                    celestial.sunRadians(),celestial.moonRadians());
            // The capture's closed volumes are static. Camera rotation,
            // exposure and changing sky illumination do not change membership.
            boolean updateMedia=pathMedia && (historyView==null ||
                x!=historyView.x || y!=historyView.y || z!=historyView.z);
            historyView=current;
            boolean historyEnabled=reservoirs.tileSize()!=0 || reservoirs.guided();
            int historyState=historyEnabled?writeBank+(reset==null?2:0):-1;
            if(!first && (historyState>=0 || updateMedia || accumulate)){
                boolean clearing=reservoirs.guided() || (reset!=null && transport!=null);
                barrier(cmd,s,pipelineStage,pipelineStage|(clearing?VK_PIPELINE_STAGE_TRANSFER_BIT:0),
                    VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_SHADER_WRITE_BIT,
                    VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_SHADER_WRITE_BIT|(clearing?VK_ACCESS_TRANSFER_WRITE_BIT:0));
            }
            if(reservoirs.guided())clearGuideBank(cmd,s);
            writeBank ^= 1;
            first=false;
            var pc=s.malloc(128);
            pc.putFloat(x).putFloat(y).putFloat(z).putFloat(halfFov);
            vector(pc,forward,(float)width/height); vector(pc,right,near); vector(pc,up,far);
            pc.putFloat(px).putFloat(py).putFloat(pz).putFloat(prevFov);
            // A resize replaces the renderer. Both views therefore use the same
            // aspect ratio, leaving one word for the two orbit angles.
            pc.putFloat(prevForward.x()).putFloat(prevForward.y()).putFloat(prevForward.z()).putInt(celestial.packedAngles());
            int sampleWord=samples | ((index & 255) << 8) | (celestial.phaseCode() << 16);
            if(retainRadiance)sampleWord|=Integer.MIN_VALUE;
            pc.putInt(sampleWord).putInt(SamplePattern.jitter(seed)).putFloat(cloudBase).putFloat(drift).putInt(seed).putFloat(skyScale);
            pc.putInt(historyState).putInt(reservoirs.shaderMode()).flip();
            if(TransportSettings.F2_VCM)pc.get(0,cameraSnapshot);
            vkCmdPushConstants(cmd,pipelineLayout,shaderStage,0,pc);
            if(transport!=null||sharc!=null||updateMedia){
                vkCmdBindDescriptorSets(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipelineLayout,0,s.longs(set),(IntBuffer)null);
                if(updateMedia)recordCameraMedia(cmd);
                if(sharc!=null)sharc.record(cmd,width,height,reset,pipelineStage);
                if(transport!=null)transport.beforeTrace(cmd,historyState<2,pipelineStage);
            }
            int stripHeight=transport==null?height:transport.stripHeight();
            for(int firstRow=0;firstRow<height;firstRow+=stripHeight){
                int rows=Math.min(stripHeight,height-firstRow);
                if(transport!=null)transport.traceStrip(cmd,firstRow,rows,pipelineStage);
                vkCmdBindPipeline(cmd,bindPoint,pipeline);
                vkCmdBindDescriptorSets(cmd,bindPoint,pipelineLayout,0,s.longs(set),(IntBuffer)null);
                if(rayGen==null)vkCmdDispatch(cmd,(width+7)/8,(rows+7)/8,1);
                else rayGen.record(cmd,s,width,rows);
            }
            if(transport!=null)transport.afterTrace(cmd,pipelineStage);
            if(index>=0 && index<3)barrier(cmd,s,pipelineStage,VK_PIPELINE_STAGE_HOST_BIT,
                VK_ACCESS_SHADER_WRITE_BIT,VK_ACCESS_HOST_READ_BIT);
            return reset!=null;
        }
    }

    private void clearGuideBank(VkCommandBuffer cmd,MemoryStack s){
        // Leave the read bank, linear accumulation and camera medium tail intact.
        long bytes=reservoirs.bytes()/2;
        vkCmdFillBuffer(cmd,history,writeBank*bytes,bytes,0);
        barrier(cmd,s,VK_PIPELINE_STAGE_TRANSFER_BIT,pipelineStage,VK_ACCESS_TRANSFER_WRITE_BIT,
            VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_SHADER_WRITE_BIT);
    }

    private void recordCameraMedia(VkCommandBuffer cmd){
        vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,cameraMedia);
        vkCmdDispatch(cmd,1,1,1);
        TransportPasses.sync(cmd,pipelineStage);
    }

    byte[] snapshotCamera(){return cameraSnapshot.clone();}

    boolean recordPhoto(VkCommandBuffer cmd,byte[] camera,int step){
        try(var s=MemoryStack.stackPush()){
            if(step==0){
                var start=VkImageMemoryBarrier.calloc(1,s);
                start.get(0).sType$Default().srcQueueFamilyIndex(VK_QUEUE_FAMILY_IGNORED).dstQueueFamilyIndex(VK_QUEUE_FAMILY_IGNORED)
                    .image(image).oldLayout(VK_IMAGE_LAYOUT_UNDEFINED).newLayout(VK_IMAGE_LAYOUT_GENERAL)
                    .dstAccessMask(VK_ACCESS_SHADER_WRITE_BIT).subresourceRange().set(VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1);
                vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,pipelineStage,0,null,null,start);
            }
            vkCmdBindDescriptorSets(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipelineLayout,0,s.longs(set),(IntBuffer)null);
            ByteBuffer snapshot=s.malloc(128).put(camera).flip();
            if(step==0 && pathMedia){
                vkCmdPushConstants(cmd,pipelineLayout,shaderStage,0,snapshot);
                recordCameraMedia(cmd);
            }
            return photo.record(cmd,pipelineLayout,pipeline,snapshot,step);
        }
    }

    void copyToMain(VkCommandBuffer cmd,long destination){
        try(var s=MemoryStack.stackPush()){
            // RR samples the guide images directly. The display copy only
            // reads the RGBA8 image and cannot make the other writes visible.
            int readers=VK_PIPELINE_STAGE_TRANSFER_BIT;
            int access=VK_ACCESS_TRANSFER_READ_BIT|VK_ACCESS_TRANSFER_WRITE_BIT;
            if(guide.length!=0){
                readers|=VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT;
                access|=VK_ACCESS_SHADER_READ_BIT;
            }
            barrier(cmd,s,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,readers,
                VK_ACCESS_MEMORY_READ_BIT|VK_ACCESS_MEMORY_WRITE_BIT,access);

            var region=VkImageCopy.calloc(1,s);
            region.get(0).srcSubresource().set(VK_IMAGE_ASPECT_COLOR_BIT,0,0,1);
            region.get(0).dstSubresource().set(VK_IMAGE_ASPECT_COLOR_BIT,0,0,1);
            region.get(0).extent().set(width,height,1);
            vkCmdCopyImage(cmd,image,VK_IMAGE_LAYOUT_GENERAL,destination,VK_IMAGE_LAYOUT_GENERAL,region);
            barrier(cmd,s,VK_PIPELINE_STAGE_TRANSFER_BIT,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,VK_ACCESS_TRANSFER_WRITE_BIT,
                VK_ACCESS_MEMORY_READ_BIT|VK_ACCESS_MEMORY_WRITE_BIT);
        }
    }
    private static void vector(ByteBuffer b,Vector3fc v,float w){b.putFloat(v.x()).putFloat(v.y()).putFloat(v.z()).putFloat(w);}
    private static void barrier(VkCommandBuffer cmd, MemoryStack s,int sourceStages,int targetStages,int source,int target){
        var m=VkMemoryBarrier.calloc(1,s);
        m.get(0).sType$Default().srcAccessMask(source).dstAccessMask(target);
        vkCmdPipelineBarrier(cmd,sourceStages,targetStages,0,m,null,null);
    }
    static final class VulkanFailure extends IllegalStateException {
        final int result;
        VulkanFailure(int result,String operation){super(operation+": "+result);this.result=result;}
    }
    static void check(int result,String msg){if(result!=VK_SUCCESS)throw new VulkanFailure(result,msg);}

    boolean hasOpticalMotion(){return TransportSettings.OPTICAL_MOTION && guide.length>5;}

    /** Borrowed image handles. Valid until this renderer is closed. */
    record Attachment(long view,long image,int format) {}
    Attachment binding(int i){
        var g=guide[i];
        return new Attachment(g.view(),g.image(),g.format());
    }
    void waitIdle(){check(vkDeviceWaitIdle(device),"wait for native renderer");}
    private void releaseHandlesAfter(int checkpoint){
        while(handles.size()>checkpoint)handles.removeLast().run();
    }
    public void close(){
        releaseHandlesAfter(0);
        for(long handle:memoryHandles)vkFreeMemory(device,handle,null);
        memoryHandles.clear();
    }
}
