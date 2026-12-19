package prism.primary;

import java.nio.IntBuffer;
import java.util.*;
import me.snowmii.dlss.api.ImageBinding;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.vulkan.*;
import static org.lwjgl.util.shaderc.Shaderc.*;
import static org.lwjgl.vulkan.VK10.*;

final class RrDisplay {
    private static final String SOURCE = """
        #version 450
        layout(local_size_x=8, local_size_y=8) in;
        layout(set=0,binding=0,rgba16f) uniform readonly image2D hdrImage;
        layout(set=0,binding=1,rgba8) uniform writeonly image2D displayImage;
        #if BLOOM == 1
        layout(set=0,binding=2,rgba16f) uniform readonly image2D bloomImage;
        #elif BLOOM == 2
        layout(set=0,binding=2,rgba32f) uniform readonly image2D bloomImage;
        #endif
        void main() {
            ivec2 p=ivec2(gl_GlobalInvocationID.xy);
            if (any(greaterThanEqual(p,imageSize(displayImage)))) return;
            vec3 hdr=imageLoad(hdrImage,p).rgb;
        #if BLOOM != 0
            hdr+=imageLoad(bloomImage,p).rgb;
        #endif
            vec3 linear=max(hdr,vec3(0));
            vec3 mapped=linear/(1.0+linear);
            vec3 srgb=mix(mapped*12.92,1.055*pow(mapped,vec3(1./2.4))-.055,greaterThan(mapped,vec3(.0031308)));
            imageStore(displayImage,p,vec4(srgb,1));
        }
        """;
    private record Key(VkDevice device,BloomSettings.Mode mode) {}
    private record Pipeline(long layout,long pipelineLayout,long pipeline) {}
    private record DisplayDispatch(VkDevice device,Pipeline pipeline,long pool,long set) {
        void record(VkCommandBuffer cmd,int w,int h){
            try(var stack=MemoryStack.stackPush()){
                barrier(cmd,stack,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                    VK_ACCESS_MEMORY_READ_BIT|VK_ACCESS_MEMORY_WRITE_BIT,VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_SHADER_WRITE_BIT);
                vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipeline.pipeline());
                vkCmdBindDescriptorSets(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipeline.pipelineLayout(),0,stack.longs(set),(IntBuffer)null);
                vkCmdDispatch(cmd,1+(w-1)/8,1+(h-1)/8,1);
                barrier(cmd,stack,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,VK_PIPELINE_STAGE_TRANSFER_BIT,
                    VK_ACCESS_SHADER_WRITE_BIT,VK_ACCESS_TRANSFER_READ_BIT);
            }
        }
        void close(){vkDestroyDescriptorPool(device,pool,null);}
    }
    private static final Map<Key,Pipeline> pipelines=new HashMap<>();

    static Runnable record(VkCommandBuffer cmd,ImageBinding src,ImageBinding dst,int w,int h){
        if(src.format()!=VK_FORMAT_R16G16B16A16_SFLOAT||dst.format()!=VK_FORMAT_R8G8B8A8_UNORM||
            src.image()==0||src.view()==0||dst.image()==0||dst.view()==0||w<1||h<1)
            throw new IllegalArgumentException("Unexpected RR storage images: "+src+" / "+dst);
        var device=cmd.getDevice();
        var localExposure=NativeBloom.prepareLocalExposure(device,src,w,h);
        if(localExposure!=null)src=localExposure.outputBinding();
        var requested=BloomSettings.current();
        NativeBloom.Frame bloom=null;
        DisplayDispatch display;
        try{
            bloom=NativeBloom.prepare(device,src,w,h,requested);
            try{
                display=prepare(device,src,dst,bloom!=null?requested:BloomSettings.Mode.OFF,bloom!=null?bloom.outputView():0);
            }catch(DisplayUnavailable unavailable){
                if(bloom==null)throw unavailable;
                bloom.close();
                NativeBloom.reportDisplayFallback(requested,w,h,unavailable.getMessage());
                bloom=null;
                display=prepare(device,src,dst,BloomSettings.Mode.OFF,0);
            }
        }catch(RuntimeException failure){
            if(bloom!=null)bloom.close();
            if(localExposure!=null)localExposure.close();
            throw failure;
        }
        if(localExposure!=null)localExposure.record(cmd);
        if(bloom!=null){bloom.record(cmd);NativeBloom.reportActive(requested);}
        display.record(cmd,w,h);
        var frame=bloom;
        var recorded=display;
        return ()->{recorded.close();if(frame!=null)frame.close();if(localExposure!=null)localExposure.close();};
    }

    private static DisplayDispatch prepare(VkDevice device,ImageBinding src,ImageBinding dst,BloomSettings.Mode mode,long glow){
        int count=glow==0?2:3;
        var pipeline=pipelines.computeIfAbsent(new Key(device,mode),key->create(device,mode,count));
        long pool=0;
        try(var stack=MemoryStack.stackPush()){
            var out=stack.mallocLong(1);
            var sizes=VkDescriptorPoolSize.calloc(1,stack);
            sizes.get(0).type(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(count);
            check(vkCreateDescriptorPool(device,VkDescriptorPoolCreateInfo.calloc(stack).sType$Default()
                .maxSets(1).pPoolSizes(sizes),null,out),"display descriptor pool");
            pool=out.get(0);
            check(vkAllocateDescriptorSets(device,VkDescriptorSetAllocateInfo.calloc(stack).sType$Default()
                .descriptorPool(pool).pSetLayouts(stack.longs(pipeline.layout())),out),"display descriptor set");
            long set=out.get(0);
            long[] views={src.view(),dst.view(),glow};
            var writes=VkWriteDescriptorSet.calloc(count,stack);
            for(int i=0;i<count;i++){
                var info=VkDescriptorImageInfo.calloc(1,stack);
                info.get(0).imageView(views[i]).imageLayout(VK_IMAGE_LAYOUT_GENERAL);
                writes.get(i).sType$Default().dstSet(set).dstBinding(i).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE)
                    .descriptorCount(1).pImageInfo(info);
            }
            vkUpdateDescriptorSets(device,writes,null);
            return new DisplayDispatch(device,pipeline,pool,set);
        }catch(RuntimeException failure){if(pool!=0)vkDestroyDescriptorPool(device,pool,null);throw failure;}
    }

    static void close(){
        NativeBloom.close();
        for(var item:pipelines.entrySet()){
            var device=item.getKey().device();var p=item.getValue();
            vkDestroyPipeline(device,p.pipeline(),null);
            vkDestroyPipelineLayout(device,p.pipelineLayout(),null);
            vkDestroyDescriptorSetLayout(device,p.layout(),null);
        }
        pipelines.clear();
    }

    static String source(BloomSettings.Mode mode){
        int variant=switch(mode){case OFF->0;case STANDARD->1;case CONVOLUTION->2;};
        return SOURCE.replace("#version 450","#version 450\n#define BLOOM "+variant);
    }
    private static Pipeline create(VkDevice device,BloomSettings.Mode mode,int count){
        long compiler=shaderc_compiler_initialize();
        if(compiler==0)throw new DisplayUnavailable("display shader compiler unavailable");
        long result=0,module=0,layout=0,pipelineLayout=0;
        try(var stack=MemoryStack.stackPush()){
            result=shaderc_compile_into_spv(compiler,source(mode),shaderc_compute_shader,"rrDisplay.comp","main",0);
            if(result==0||shaderc_result_get_compilation_status(result)!=shaderc_compilation_status_success)
                throw new DisplayUnavailable(result==0?"no display shader output":shaderc_result_get_error_message(result));
            var out=stack.mallocLong(1);
            check(vkCreateShaderModule(device,VkShaderModuleCreateInfo.calloc(stack).sType$Default()
                .pCode(shaderc_result_get_bytes(result)),null,out),"display shader module");
            module=out.get(0);
            var bindings=VkDescriptorSetLayoutBinding.calloc(count,stack);
            for(int i=0;i<count;i++)bindings.get(i).binding(i).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE)
                .descriptorCount(1).stageFlags(VK_SHADER_STAGE_COMPUTE_BIT);
            check(vkCreateDescriptorSetLayout(device,VkDescriptorSetLayoutCreateInfo.calloc(stack).sType$Default()
                .pBindings(bindings),null,out),"display descriptor layout");
            layout=out.get(0);
            check(vkCreatePipelineLayout(device,VkPipelineLayoutCreateInfo.calloc(stack).sType$Default()
                .pSetLayouts(stack.longs(layout)),null,out),"display pipeline layout");
            pipelineLayout=out.get(0);
            var pipe=VkComputePipelineCreateInfo.calloc(1,stack);
            pipe.get(0).sType$Default().layout(pipelineLayout).basePipelineIndex(-1).stage()
                .sType$Default().stage(VK_SHADER_STAGE_COMPUTE_BIT).module(module).pName(stack.UTF8("main"));
            check(vkCreateComputePipelines(device,0,pipe,null,out),"display compute pipeline");
            return new Pipeline(layout,pipelineLayout,out.get(0));
        }catch(RuntimeException failure){
            if(pipelineLayout!=0)vkDestroyPipelineLayout(device,pipelineLayout,null);
            if(layout!=0)vkDestroyDescriptorSetLayout(device,layout,null);
            throw failure;
        }finally{
            if(module!=0)vkDestroyShaderModule(device,module,null);
            if(result!=0)shaderc_result_release(result);
            shaderc_compiler_release(compiler);
        }
    }

    private static void barrier(VkCommandBuffer cmd,MemoryStack stack,int sourceStage,int destStage,int source,int dest){
        var memory=VkMemoryBarrier.calloc(1,stack);
        memory.get(0).sType$Default().srcAccessMask(source).dstAccessMask(dest);
        vkCmdPipelineBarrier(cmd,sourceStage,destStage,0,memory,null,null);
    }
    private static void check(int result,String operation){
        if(result==VK_ERROR_DEVICE_LOST)throw new IllegalStateException(operation+": Vulkan device lost");
        if(result!=VK_SUCCESS)throw new DisplayUnavailable(operation+": VkResult "+result);
    }
    private static final class DisplayUnavailable extends RuntimeException {
        DisplayUnavailable(String message){super(message);}
    }
}
