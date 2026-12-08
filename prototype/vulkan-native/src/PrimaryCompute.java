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
    private final long image,imageMemory,view,voxels,voxelMemory,layout,pipelineLayout,pipeline,pool,set,probe,probeMemory;
    private boolean first=true;
    private SharcCache sharc;
    private final PathDispatch dispatch=PathDispatch.selected();
    private final int shaderStage=dispatch.isRayGen()?VK_SHADER_STAGE_RAYGEN_BIT_KHR:VK_SHADER_STAGE_COMPUTE_BIT;
    private final int pipelineStage=dispatch.isRayGen()?VK_PIPELINE_STAGE_RAY_TRACING_SHADER_BIT_KHR:VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT;
    private final int bindPoint=dispatch.isRayGen()?VK_PIPELINE_BIND_POINT_RAY_TRACING_KHR:VK_PIPELINE_BIND_POINT_COMPUTE;
    private RayGenDispatch rayGen;
    private record Guide(long image,long memory,long view,int format,int bytesPerPixel){}
    private final Guide[] guide=new Guide[6];
    private static final int PROBE_BYTES=3*144*8*4;

    PrimaryCompute(VkDevice device,int width,int height,int[] map,HardwareScene hardware,boolean contacts) throws Exception {
        this.device=device; this.width=width; this.height=height;
        this.hardware=hardware;this.contacts=contacts;
        try(var s=MemoryStack.stackPush()) {
            String source=shaderSource();
            String header=shaderHeader();
            var sharcModules=SharcSources.maybe(source,header,SharcDeviceFeatures.enabled(device));
            int baseBindingCount=hardware==null?9:11;
            int bindingCount=baseBindingCount+(sharcModules==null?0:2);
            LongBuffer out=s.mallocLong(1);
            var img=VkImageCreateInfo.calloc(s).sType$Default().imageType(VK_IMAGE_TYPE_2D).format(VK_FORMAT_R8G8B8A8_UNORM)
                .mipLevels(1).arrayLayers(1).samples(VK_SAMPLE_COUNT_1_BIT).tiling(VK_IMAGE_TILING_OPTIMAL)
                .usage(VK_IMAGE_USAGE_STORAGE_BIT|VK_IMAGE_USAGE_TRANSFER_SRC_BIT).sharingMode(VK_SHARING_MODE_EXCLUSIVE).initialLayout(VK_IMAGE_LAYOUT_UNDEFINED);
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
            guide[0]=newGuide(s,VK_FORMAT_R16G16B16A16_SFLOAT,8);
            guide[1]=newGuide(s,VK_FORMAT_R16G16B16A16_SFLOAT,8);
            guide[2]=newGuide(s,VK_FORMAT_R16G16B16A16_SFLOAT,8);
            guide[3]=newGuide(s,VK_FORMAT_R16G16B16A16_SFLOAT,8);
            guide[4]=newGuide(s,VK_FORMAT_R32_SFLOAT,4);
            guide[5]=newGuide(s,VK_FORMAT_R16G16_SFLOAT,4);
            long bytes=map.length*4L;
            check(vkCreateBuffer(device,VkBufferCreateInfo.calloc(s).sType$Default().size(bytes)
                .usage(VK_BUFFER_USAGE_STORAGE_BUFFER_BIT).sharingMode(VK_SHARING_MODE_EXCLUSIVE),null,out),"terrain buffer");
            voxels=out.get(0);
            handles.add(()->vkDestroyBuffer(device,voxels,null));
            vkGetBufferMemoryRequirements(device,voxels,req);
            voxelMemory=allocate(s,req,VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT|VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
            check(vkBindBufferMemory(device,voxels,voxelMemory,0),"terrain bind");
            PointerBuffer address=s.mallocPointer(1);
            check(vkMapMemory(device,voxelMemory,0,bytes,0,address),"terrain map");
            MemoryUtil.memIntBuffer(address.get(0),map.length).put(map);
            vkUnmapMemory(device,voxelMemory);

            check(vkCreateBuffer(device,VkBufferCreateInfo.calloc(s).sType$Default().size(PROBE_BYTES)
                .usage(VK_BUFFER_USAGE_STORAGE_BUFFER_BIT).sharingMode(VK_SHARING_MODE_EXCLUSIVE),null,out),"probe buffer");
            probe=out.get(0);
            handles.add(()->vkDestroyBuffer(device,probe,null));
            vkGetBufferMemoryRequirements(device,probe,req);
            probeMemory=allocate(s,req,VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT|VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
            check(vkBindBufferMemory(device,probe,probeMemory,0),"probe bind");
            int asDescriptorType=hardware!=null&&hardware.partitioned()?VK_DESCRIPTOR_TYPE_PARTITIONED_ACCELERATION_STRUCTURE_NV:
                VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR;
            var bindings=VkDescriptorSetLayoutBinding.calloc(bindingCount,s);
            bindings.get(0).binding(0).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(1).stageFlags(shaderStage);
            bindings.get(1).binding(1).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(1).stageFlags(shaderStage);
            bindings.get(2).binding(2).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(1).stageFlags(shaderStage);
            for(int i=0;i<guide.length;i++)bindings.get(i+3).binding(i+3).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(1).stageFlags(shaderStage);
            if(hardware!=null){
                bindings.get(9).binding(9).descriptorType(asDescriptorType).descriptorCount(1).stageFlags(shaderStage);
                bindings.get(10).binding(10).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(1).stageFlags(shaderStage);
            }
            if(sharcModules!=null){
                bindings.get(baseBindingCount).binding(SharcSources.ADDRESS_BINDING).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
                    .descriptorCount(1).stageFlags(shaderStage);
                bindings.get(baseBindingCount+1).binding(SharcSources.COUNTER_BINDING).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
                    .descriptorCount(1).stageFlags(shaderStage);
            }
            check(vkCreateDescriptorSetLayout(device,VkDescriptorSetLayoutCreateInfo.calloc(s).sType$Default().pBindings(bindings),null,out),"descriptor layout");
            layout=out.get(0);
            handles.add(()->vkDestroyDescriptorSetLayout(device,layout,null));
            var push=VkPushConstantRange.calloc(1,s);
            push.get(0).stageFlags(shaderStage).offset(0).size(120);
            check(vkCreatePipelineLayout(device,VkPipelineLayoutCreateInfo.calloc(s).sType$Default()
                .pSetLayouts(s.longs(layout)).pPushConstantRanges(push),null,out),"pipeline layout");
            pipelineLayout=out.get(0);
            handles.add(()->vkDestroyPipelineLayout(device,pipelineLayout,null));
            if(sharcModules!=null) {
                try {
                    sharc=new SharcCache(device, sharcModules, (text,name) -> compile(s,text,name,true));
                    handles.add(sharc::close);
                } catch (IllegalStateException failure) {
                    if(failure instanceof VulkanFailure reason && reason.result==VK_ERROR_DEVICE_LOST)throw failure;
                    System.out.printf("PRISM_SHARC_DISABLED reason=%s%n",failure.getMessage());
                }
            }
            pipeline=dispatch.isRayGen()
                ?compile(s,dispatch.shaderSource(source,hardware!=null,contacts),"prism-primary.rgen",true,true)
                :sharc==null?compile(s,source.replace("#version 450",header),"prism-primary.comp",hardware!=null):0;
            if(rayGen!=null)handles.add(rayGen::close);
            else if(pipeline!=0)handles.add(()->vkDestroyPipeline(device,pipeline,null));
            var sizes=VkDescriptorPoolSize.calloc(hardware==null?2:3,s);
            sizes.get(0).type(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(7);
            sizes.get(1).type(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount((hardware==null?2:3)+(sharcModules==null?0:2));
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
            var writes=VkWriteDescriptorSet.calloc(bindingCount,s);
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
                writes.get(9).sType$Default().dstSet(set).dstBinding(9).descriptorType(asDescriptorType)
                    .descriptorCount(1).pNext(acceleration);
                var primitiveMap=VkDescriptorBufferInfo.calloc(1,s);
                primitiveMap.get(0).buffer(hardware.primitiveMap()).offset(0).range(hardware.primitiveMapBytes());
                writes.get(10).sType$Default().dstSet(set).dstBinding(10).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
                    .descriptorCount(1).pBufferInfo(primitiveMap);
            }
            if(sharc!=null)sharc.descriptors(s,writes,set,baseBindingCount);
            else if(sharcModules!=null)writes.limit(baseBindingCount);
            vkUpdateDescriptorSets(device,writes,null);
        }catch(Exception | Error failure){
            close();
            throw failure;
        }
    }

    private Guide newGuide(MemoryStack s,int format,int stride) {
        var out=s.mallocLong(1);
        var info=VkImageCreateInfo.calloc(s).sType$Default().imageType(VK_IMAGE_TYPE_2D).format(format)
            .mipLevels(1).arrayLayers(1).samples(VK_SAMPLE_COUNT_1_BIT).tiling(VK_IMAGE_TILING_OPTIMAL)
            .usage(VK_IMAGE_USAGE_STORAGE_BIT|VK_IMAGE_USAGE_TRANSFER_SRC_BIT|VK_IMAGE_USAGE_SAMPLED_BIT)
            .sharingMode(VK_SHARING_MODE_EXCLUSIVE).initialLayout(VK_IMAGE_LAYOUT_UNDEFINED);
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
            allocatedBytes+=req.size();
            memoryHandles.add(handle);
            return handle;
        }
        throw new IllegalStateException("No Vulkan memory type");
    }

    private static String shaderSource() throws java.io.IOException {
        try(var in=PrimaryCompute.class.getResourceAsStream("/prism-primary.comp")) {
            if(in==null)throw new IllegalStateException("Missing path tracing kernel");
            return new String(in.readAllBytes(),java.nio.charset.StandardCharsets.UTF_8);
        }
    }
    private String shaderHeader() {
        String header=hardware==null?"#version 450":"#version 460\n#define PRISM_HARDWARE_RAYS 1";
        if(hardware!=null && hardware.clustered())header+="\n#define PRISM_CLUSTERS 1";
        if(hardware!=null && hardware.opacity())header+="\n#define PRISM_OPACITY 1";
        if(hardware!=null && RayVariants.travel())header+="\n#define PRISM_STREAM_REPLAY 1";
        if(hardware!=null && RayVariants.edit())header+="\n#define PRISM_NATIVE_EDIT 1";
        if(contacts)header+="\n#define PRISM_CONTACTS 1";
        return header;
    }
    private long compile(MemoryStack s,String source,String name,boolean vulkan12) {
        return compile(s,source,name,vulkan12,false);
    }

    private long compile(MemoryStack s,String source,String name,boolean vulkan12,boolean rayGeneration) {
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

    void record(VkCommandBuffer cmd,long destination,float x,float y,float z,float halfFov,
                Vector3fc forward,Vector3fc right,Vector3fc up,float px,float py,float pz,float prevFov,Vector3fc prevForward,int index,float near,float far,float cloudBase,float drift,int seed,int samples,float skyScale) {
        try(var s=MemoryStack.stackPush()){
            boolean sharcSceneUpdate=sharc!=null && hardware!=null && hardware.willUpdate();
            if(hardware!=null){
                boolean building=hardware.needsBuild();
                var stage=hardware.willUpdate()?NativeTelemetry.Stage.AS_UPDATE:NativeTelemetry.Stage.AS_INITIAL;
                if(building)NativeTelemetry.begin(cmd,stage);
                hardware.recordOnce(cmd);
                if(building)NativeTelemetry.end(cmd,stage);
            }
            var start=VkImageMemoryBarrier.calloc(1+guide.length,s);
            for(int i=0;i<=guide.length;i++){
                start.get(i).sType$Default().srcQueueFamilyIndex(VK_QUEUE_FAMILY_IGNORED).dstQueueFamilyIndex(VK_QUEUE_FAMILY_IGNORED)
                    .image(i==0?image:guide[i-1].image()).oldLayout(first?VK_IMAGE_LAYOUT_UNDEFINED:VK_IMAGE_LAYOUT_GENERAL).newLayout(VK_IMAGE_LAYOUT_GENERAL)
                    .srcAccessMask(first?0:VK_ACCESS_MEMORY_READ_BIT|VK_ACCESS_MEMORY_WRITE_BIT).dstAccessMask(VK_ACCESS_SHADER_WRITE_BIT)
                    .subresourceRange().set(VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1);
            }
            vkCmdPipelineBarrier(cmd,first?VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT:VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                pipelineStage,0,null,null,start);
            first=false;
            var pc=s.malloc(120);
            pc.putFloat(x).putFloat(y).putFloat(z).putFloat(halfFov);
            vector(pc,forward,(float)width/height); vector(pc,right,near); vector(pc,up,far);
            pc.putFloat(px).putFloat(py).putFloat(pz).putFloat(prevFov);
            vector(pc,prevForward,(float)width/height);
            pc.putInt(samples).putInt(index).putFloat(cloudBase).putFloat(drift).putInt(seed).putFloat(skyScale).flip();
            if(sharc==null)vkCmdBindPipeline(cmd,bindPoint,pipeline);
            vkCmdBindDescriptorSets(cmd,bindPoint,pipelineLayout,0,s.longs(set),(IntBuffer)null);
            vkCmdPushConstants(cmd,pipelineLayout,shaderStage,0,pc);
            if(sharc==null){
                NativeTelemetry.begin(cmd,NativeTelemetry.Stage.TRACE,pipelineStage);
                if(rayGen==null)vkCmdDispatch(cmd,(width+7)/8,(height+7)/8,1);
                else rayGen.record(cmd,s,width,height);
                NativeTelemetry.end(cmd,NativeTelemetry.Stage.TRACE);
            }
            else sharc.record(cmd,width,height,cloudBase,drift,skyScale,
                (x-px)*(x-px)+(y-py)*(y-py)+(z-pz)*(z-pz)>16 || prevForward.dot(forward)<.90f ||
                Math.abs(halfFov-prevFov)>.10f || sharcSceneUpdate, seed==Integer.getInteger("prism.sharc.resetFrame",-1));
            if(index>=0 && index<3)barrier(cmd,s,pipelineStage,VK_PIPELINE_STAGE_HOST_BIT,
                VK_ACCESS_SHADER_WRITE_BIT,VK_ACCESS_HOST_READ_BIT);
            barrier(cmd,s,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,VK_PIPELINE_STAGE_TRANSFER_BIT,
                VK_ACCESS_MEMORY_READ_BIT|VK_ACCESS_MEMORY_WRITE_BIT,VK_ACCESS_TRANSFER_READ_BIT|VK_ACCESS_TRANSFER_WRITE_BIT);

            var region=VkImageCopy.calloc(1,s);
            region.get(0).srcSubresource().set(VK_IMAGE_ASPECT_COLOR_BIT,0,0,1);
            region.get(0).dstSubresource().set(VK_IMAGE_ASPECT_COLOR_BIT,0,0,1);
            region.get(0).extent().set(width,height,1);
            NativeTelemetry.begin(cmd,NativeTelemetry.Stage.GUIDE_COPY);
            vkCmdCopyImage(cmd,image,VK_IMAGE_LAYOUT_GENERAL,destination,VK_IMAGE_LAYOUT_GENERAL,region);
            NativeTelemetry.end(cmd,NativeTelemetry.Stage.GUIDE_COPY);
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

    me.snowmii.dlss.api.ImageBinding binding(int i){
        var g=guide[i];
        return new me.snowmii.dlss.api.ImageBinding(g.view(),g.image(),g.format());
    }
    private long allocatedBytes;
    long allocatedBytes(){return allocatedBytes+(sharc==null?0:sharc.allocatedBytes());}
    void waitIdle(){check(vkDeviceWaitIdle(device),"wait for native renderer");}
    public void close(){
        for(int i=handles.size()-1;i>=0;i--)handles.get(i).run();
        handles.clear();
        for(long handle:memoryHandles)vkFreeMemory(device,handle,null);
        memoryHandles.clear();
    }
}
