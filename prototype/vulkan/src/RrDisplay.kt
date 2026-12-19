package prism.primary

import me.snowmii.dlss.api.ImageBinding
import org.lwjgl.system.MemoryStack
import org.lwjgl.util.shaderc.Shaderc.*
import org.lwjgl.vulkan.*
import org.lwjgl.vulkan.VK10.*

object RrDisplay {
    private const val SOURCE =
        """#version 450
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
"""

    @JvmRecord
    private data class Pipeline(
        val device: VkDevice,
        val layout: Long,
        val pipelineLayout: Long,
        val pipeline: Long,
    )

    private var persistent: Pipeline? = null

    @JvmStatic
    fun record(
        cmd: VkCommandBuffer,
        src: ImageBinding,
        dst: ImageBinding,
        w: Int,
        h: Int,
    ): Runnable {
        if (
            src.format() != VK_FORMAT_R16G16B16A16_SFLOAT ||
                dst.format() != VK_FORMAT_R8G8B8A8_UNORM ||
                src.image() == 0L ||
                src.view() == 0L ||
                dst.image() == 0L ||
                dst.view() == 0L ||
                w < 1 ||
                h < 1
        ) {
            throw IllegalArgumentException("Unexpected RR storage images: " + src + " / " + dst)
        }
        val dev = cmd.getDevice()
        if (persistent == null) {
            persistent = create(dev)
        }
        if (persistent!!.device !== dev)
            throw IllegalStateException("Vulkan device changed during QA")
        val layout = persistent!!.layout
        val pipelineLayout = persistent!!.pipelineLayout
        val pipeline = persistent!!.pipeline
        MemoryStack.stackPush().use { stack ->
            val out = stack.mallocLong(1)
            val sizes = VkDescriptorPoolSize.calloc(1, stack)
            sizes.get(0).type(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(2)
            check(
                vkCreateDescriptorPool(
                    dev,
                    VkDescriptorPoolCreateInfo.calloc(stack)
                        .`sType$Default`()
                        .maxSets(1)
                        .pPoolSizes(sizes),
                    null,
                    out,
                ),
                "descriptor pool",
            )
            val pool = out.get(0)
            check(
                vkAllocateDescriptorSets(
                    dev,
                    VkDescriptorSetAllocateInfo.calloc(stack)
                        .`sType$Default`()
                        .descriptorPool(pool)
                        .pSetLayouts(stack.longs(layout)),
                    out,
                ),
                "descriptor set",
            )
            val set = out.get(0)
            val sourceInfo = VkDescriptorImageInfo.calloc(1, stack)
            sourceInfo.get(0).imageView(src.view()).imageLayout(VK_IMAGE_LAYOUT_GENERAL)
            val destInfo = VkDescriptorImageInfo.calloc(1, stack)
            destInfo.get(0).imageView(dst.view()).imageLayout(VK_IMAGE_LAYOUT_GENERAL)
            val writes = VkWriteDescriptorSet.calloc(2, stack)
            for (i in 0 until 2) {
                writes
                    .get(i)
                    .`sType$Default`()
                    .dstSet(set)
                    .dstBinding(i)
                    .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE)
                    .descriptorCount(1)
                    .pImageInfo(if (i == 0) sourceInfo else destInfo)
            }
            vkUpdateDescriptorSets(dev, writes, null)
            barrier(
                cmd,
                stack,
                VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                VK_ACCESS_MEMORY_READ_BIT or VK_ACCESS_MEMORY_WRITE_BIT,
                VK_ACCESS_SHADER_READ_BIT or VK_ACCESS_SHADER_WRITE_BIT,
            )
            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline)
            vkCmdBindDescriptorSets(
                cmd,
                VK_PIPELINE_BIND_POINT_COMPUTE,
                pipelineLayout,
                0,
                stack.longs(set),
                null as java.nio.IntBuffer?,
            )
            vkCmdDispatch(cmd, (w + 7) / 8, (h + 7) / 8, 1)
            barrier(
                cmd,
                stack,
                VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                VK_PIPELINE_STAGE_TRANSFER_BIT,
                VK_ACCESS_SHADER_WRITE_BIT,
                VK_ACCESS_TRANSFER_READ_BIT,
            )
            return Runnable { vkDestroyDescriptorPool(dev, pool, null) }
        }
    }

    @JvmStatic
    fun close() {
        if (persistent == null) return
        val p = persistent
        persistent = null
        vkDestroyPipeline(p!!.device, p.pipeline, null)
        vkDestroyPipelineLayout(p.device, p.pipelineLayout, null)
        vkDestroyDescriptorSetLayout(p.device, p.layout, null)
    }

    private fun create(dev: VkDevice): Pipeline {
        val compiler = shaderc_compiler_initialize()
        if (compiler == 0L) throw IllegalStateException("shaderc compiler allocation")
        var result = 0L
        try {
            MemoryStack.stackPush().use { stack ->
                result =
                    shaderc_compile_into_spv(
                        compiler,
                        SOURCE,
                        shaderc_compute_shader,
                        "rrDisplay.comp",
                        "main",
                        0L,
                    )
                if (result == 0L) throw IllegalStateException("shaderc result allocation")
                if (
                    shaderc_result_get_compilation_status(result) !=
                        shaderc_compilation_status_success
                )
                    throw IllegalStateException(shaderc_result_get_error_message(result))
                val out = stack.mallocLong(1)
                check(
                    vkCreateShaderModule(
                        dev,
                        VkShaderModuleCreateInfo.calloc(stack)
                            .`sType$Default`()
                            .pCode(shaderc_result_get_bytes(result)!!),
                        null,
                        out,
                    ),
                    "shader module",
                )
                val module = out.get(0)
                val bindings = VkDescriptorSetLayoutBinding.calloc(2, stack)
                for (i in 0 until 2) {
                    bindings
                        .get(i)
                        .binding(i)
                        .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE)
                        .descriptorCount(1)
                        .stageFlags(VK_SHADER_STAGE_COMPUTE_BIT)
                }
                check(
                    vkCreateDescriptorSetLayout(
                        dev,
                        VkDescriptorSetLayoutCreateInfo.calloc(stack)
                            .`sType$Default`()
                            .pBindings(bindings),
                        null,
                        out,
                    ),
                    "descriptor layout",
                )
                val layout = out.get(0)
                check(
                    vkCreatePipelineLayout(
                        dev,
                        VkPipelineLayoutCreateInfo.calloc(stack)
                            .`sType$Default`()
                            .pSetLayouts(stack.longs(layout)),
                        null,
                        out,
                    ),
                    "pipeline layout",
                )
                val pipelineLayout = out.get(0)
                val pipe = VkComputePipelineCreateInfo.calloc(1, stack)
                pipe
                    .get(0)
                    .`sType$Default`()
                    .layout(pipelineLayout)
                    .basePipelineIndex(-1)
                    .stage()
                    .`sType$Default`()
                    .stage(VK_SHADER_STAGE_COMPUTE_BIT)
                    .module(module)
                    .pName(stack.UTF8("main"))
                check(vkCreateComputePipelines(dev, 0L, pipe, null, out), "compute pipeline")
                val pipeline = out.get(0)
                vkDestroyShaderModule(dev, module, null)
                return Pipeline(dev, layout, pipelineLayout, pipeline)
            }
        } finally {
            if (result != 0L) {
                shaderc_result_release(result)
            }
            shaderc_compiler_release(compiler)
        }
    }

    private fun barrier(
        cmd: VkCommandBuffer,
        stack: MemoryStack,
        sourceStage: Int,
        destStage: Int,
        source: Int,
        dest: Int,
    ) {
        val memory = VkMemoryBarrier.calloc(1, stack)
        memory.get(0).`sType$Default`().srcAccessMask(source).dstAccessMask(dest)
        vkCmdPipelineBarrier(cmd, sourceStage, destStage, 0, memory, null, null)
    }

    private fun check(result: Int, operation: String) {
        if (result != VK_SUCCESS) throw IllegalStateException(operation + ": VkResult " + result)
    }
}
