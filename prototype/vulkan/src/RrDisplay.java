package prism.primary;

import java.nio.LongBuffer;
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
        void main() {
            ivec2 p=ivec2(gl_GlobalInvocationID.xy);
            if (any(greaterThanEqual(p,imageSize(displayImage)))) return;
            vec3 linear=max(imageLoad(hdrImage,p).rgb,vec3(0));
            vec3 mapped=linear/(1.0+linear);
            vec3 srgb=mix(mapped*12.92,1.055*pow(mapped,vec3(1./2.4))-.055,greaterThan(mapped,vec3(.0031308)));

            imageStore(displayImage,p,vec4(srgb,1));
        }
        """;

    private record Pipeline(VkDevice device,long layout,long pipelineLayout,long pipeline) {}
    private static Pipeline persistent;
    static Runnable record(VkCommandBuffer cmd, ImageBinding src, ImageBinding dst, int w, int h) {
        if (src.format()!=VK_FORMAT_R16G16B16A16_SFLOAT || dst.format()!=VK_FORMAT_R8G8B8A8_UNORM ||
                src.image()==0 || src.view()==0 || dst.image()==0 || dst.view()==0 || w<1 || h<1) {
            throw new IllegalArgumentException("Unexpected RR storage images: "+src+" / "+dst);
        }
        var dev=cmd.getDevice();

        if (persistent==null) persistent=create(dev);
        if (persistent.device()!=dev) throw new IllegalStateException("Vulkan device changed during QA");
        var layout=persistent.layout();
        var pipelineLayout=persistent.pipelineLayout();
        var pipeline=persistent.pipeline();
        try (var stack=MemoryStack.stackPush()) {
            var out=stack.mallocLong(1);
            var sizes=VkDescriptorPoolSize.calloc(1,stack);
            sizes.get(0).type(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(2);
            check(vkCreateDescriptorPool(dev,VkDescriptorPoolCreateInfo.calloc(stack).sType$Default()
                .maxSets(1).pPoolSizes(sizes),null,out),"descriptor pool");
            long pool=out.get(0);
            check(vkAllocateDescriptorSets(dev,VkDescriptorSetAllocateInfo.calloc(stack).sType$Default()
                .descriptorPool(pool).pSetLayouts(stack.longs(layout)),out),"descriptor set");
            long set=out.get(0);
            var sourceInfo=VkDescriptorImageInfo.calloc(1,stack);
            sourceInfo.get(0).imageView(src.view()).imageLayout(VK_IMAGE_LAYOUT_GENERAL);
            var destInfo=VkDescriptorImageInfo.calloc(1,stack);
            destInfo.get(0).imageView(dst.view()).imageLayout(VK_IMAGE_LAYOUT_GENERAL);
            var writes=VkWriteDescriptorSet.calloc(2,stack);
            for(int i=0;i<2;i++) writes.get(i).sType$Default().dstSet(set).dstBinding(i)
                .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(1)
                .pImageInfo(i==0?sourceInfo:destInfo);
            vkUpdateDescriptorSets(dev,writes,null);
            barrier(cmd,stack,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                VK_ACCESS_MEMORY_READ_BIT|VK_ACCESS_MEMORY_WRITE_BIT,VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_SHADER_WRITE_BIT);
            vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipeline);
            vkCmdBindDescriptorSets(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipelineLayout,0,stack.longs(set),(java.nio.IntBuffer)null);
            vkCmdDispatch(cmd,(w+7)/8,(h+7)/8,1);
            barrier(cmd,stack,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,VK_PIPELINE_STAGE_TRANSFER_BIT,
                VK_ACCESS_SHADER_WRITE_BIT,VK_ACCESS_TRANSFER_READ_BIT);

            return () -> vkDestroyDescriptorPool(dev,pool,null);
        }
    }

    static void close() {
        if (persistent==null) return;
        var p=persistent;
        persistent=null;
        vkDestroyPipeline(p.device(),p.pipeline(),null);
        vkDestroyPipelineLayout(p.device(),p.pipelineLayout(),null);
        vkDestroyDescriptorSetLayout(p.device(),p.layout(),null);
    }

    private static Pipeline create(VkDevice dev) {
        long compiler=shaderc_compiler_initialize();
        if (compiler==0) throw new IllegalStateException("shaderc compiler allocation");
        long result=0;
        try (var stack=MemoryStack.stackPush()) {
            result=shaderc_compile_into_spv(compiler,SOURCE,shaderc_compute_shader,"rrDisplay.comp","main",0);
            if (result==0) throw new IllegalStateException("shaderc result allocation");
            if (shaderc_result_get_compilation_status(result)!=shaderc_compilation_status_success)
                throw new IllegalStateException(shaderc_result_get_error_message(result));
            var out=stack.mallocLong(1);
            check(vkCreateShaderModule(dev,VkShaderModuleCreateInfo.calloc(stack).sType$Default()
                .pCode(shaderc_result_get_bytes(result)),null,out),"shader module");
            long module=out.get(0);
            var bindings=VkDescriptorSetLayoutBinding.calloc(2,stack);
            for(int i=0;i<2;i++) bindings.get(i).binding(i).descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE)
                .descriptorCount(1).stageFlags(VK_SHADER_STAGE_COMPUTE_BIT);
            check(vkCreateDescriptorSetLayout(dev,VkDescriptorSetLayoutCreateInfo.calloc(stack).sType$Default()
                .pBindings(bindings),null,out),"descriptor layout");
            long layout=out.get(0);
            check(vkCreatePipelineLayout(dev,VkPipelineLayoutCreateInfo.calloc(stack).sType$Default()
                .pSetLayouts(stack.longs(layout)),null,out),"pipeline layout");
            long pipelineLayout=out.get(0);
            var pipe=VkComputePipelineCreateInfo.calloc(1,stack);
            pipe.get(0).sType$Default().layout(pipelineLayout).basePipelineIndex(-1).stage()
                .sType$Default().stage(VK_SHADER_STAGE_COMPUTE_BIT).module(module).pName(stack.UTF8("main"));
            check(vkCreateComputePipelines(dev,0,pipe,null,out),"compute pipeline");
            long pipeline=out.get(0);
            vkDestroyShaderModule(dev,module,null);

            return new Pipeline(dev,layout,pipelineLayout,pipeline);
        } finally {
            if(result!=0) shaderc_result_release(result);
            shaderc_compiler_release(compiler);
        }
    }

    private static void barrier(VkCommandBuffer cmd, MemoryStack stack, int sourceStage, int destStage, int source, int dest) {
        var memory=VkMemoryBarrier.calloc(1,stack);
        memory.get(0).sType$Default().srcAccessMask(source).dstAccessMask(dest);
        vkCmdPipelineBarrier(cmd,sourceStage,destStage,0,memory,null,null);
    }
    private static void check(int result,String operation) {
        if(result!=VK_SUCCESS) throw new IllegalStateException(operation+": VkResult "+result);
    }
}
