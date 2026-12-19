package prism.primary

import java.nio.IntBuffer
import java.util.*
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
"""

    @JvmRecord private data class Key(val device: VkDevice, val mode: BloomSettings.Mode)

    @JvmRecord
    private data class Pipeline(val layout: Long, val pipelineLayout: Long, val pipeline: Long)

    @JvmRecord
    private data class DisplayDispatch(
        val device: VkDevice,
        val pipeline: Pipeline,
        val pool: Long,
        val set: Long,
    ) {
        fun record(cmd: VkCommandBuffer, w: Int, h: Int) {
            MemoryStack.stackPush().use { stack ->
                barrier(
                    cmd,
                    stack,
                    VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                    VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                    VK_ACCESS_MEMORY_READ_BIT or VK_ACCESS_MEMORY_WRITE_BIT,
                    VK_ACCESS_SHADER_READ_BIT or VK_ACCESS_SHADER_WRITE_BIT,
                )
                vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline.pipeline)
                vkCmdBindDescriptorSets(
                    cmd,
                    VK_PIPELINE_BIND_POINT_COMPUTE,
                    pipeline.pipelineLayout,
                    0,
                    stack.longs(set),
                    null as IntBuffer?,
                )
                vkCmdDispatch(cmd, 1 + (w - 1) / 8, 1 + (h - 1) / 8, 1)
                barrier(
                    cmd,
                    stack,
                    VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                    VK_PIPELINE_STAGE_TRANSFER_BIT,
                    VK_ACCESS_SHADER_WRITE_BIT,
                    VK_ACCESS_TRANSFER_READ_BIT,
                )
            }
        }

        fun close() {
            vkDestroyDescriptorPool(device, pool, null)
        }
    }

    private val pipelines: MutableMap<Key, Pipeline> = HashMap<RrDisplay.Key, RrDisplay.Pipeline>()

    @JvmStatic
    fun record(
        cmd: VkCommandBuffer,
        src: ImageBinding,
        dst: ImageBinding,
        w: Int,
        h: Int,
    ): Runnable {
        var src = src
        if (
            src.format() != VK_FORMAT_R16G16B16A16_SFLOAT ||
                dst.format() != VK_FORMAT_R8G8B8A8_UNORM ||
                src.image() == 0L ||
                src.view() == 0L ||
                dst.image() == 0L ||
                dst.view() == 0L ||
                w < 1 ||
                h < 1
        )
            throw IllegalArgumentException("Unexpected RR storage images: " + src + " / " + dst)
        val device = cmd.getDevice()
        val localExposure = NativeBloom.prepareLocalExposure(device, src, w, h)
        if (localExposure != null) {
            src = localExposure.outputBinding()
        }
        val requested = BloomSettings.current()
        var bloom: NativeBloom.Frame? = null
        var display: DisplayDispatch
        try {
            bloom = NativeBloom.prepare(device, src, w, h, requested)
            try {
                display =
                    prepare(
                        device,
                        src,
                        dst,
                        if (bloom != null) requested else BloomSettings.Mode.OFF,
                        if (bloom != null) bloom.outputView() else 0L,
                    )
            } catch (unavailable: DisplayUnavailable) {
                if (bloom == null) throw unavailable
                bloom.close()
                NativeBloom.reportDisplayFallback(requested, w, h, unavailable.message)
                bloom = null
                display = prepare(device, src, dst, BloomSettings.Mode.OFF, 0L)
            }
        } catch (failure: RuntimeException) {
            if (bloom != null) {
                bloom.close()
            }
            if (localExposure != null) {
                localExposure.close()
            }
            throw failure
        }
        if (localExposure != null) {
            localExposure.record(cmd)
        }
        if (bloom != null) {
            bloom.record(cmd)
            NativeBloom.reportActive(requested)
        }
        display.record(cmd, w, h)
        val frame = bloom
        val recorded = display
        return Runnable {
            recorded.close()
            if (frame != null) {
                frame.close()
            }
            if (localExposure != null) {
                localExposure.close()
            }
        }
    }

    private fun prepare(
        device: VkDevice,
        src: ImageBinding,
        dst: ImageBinding,
        mode: BloomSettings.Mode,
        glow: Long,
    ): DisplayDispatch {
        val count = if (glow == 0L) 2 else 3
        val pipeline =
            pipelines.computeIfAbsent(Key(device, mode), { key -> create(device, mode, count) })
        var pool = 0L
        try {
            MemoryStack.stackPush().use { stack ->
                val out = stack.mallocLong(1)
                val sizes = VkDescriptorPoolSize.calloc(1, stack)
                sizes.get(0).type(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(count)
                check(
                    vkCreateDescriptorPool(
                        device,
                        VkDescriptorPoolCreateInfo.calloc(stack)
                            .`sType$Default`()
                            .maxSets(1)
                            .pPoolSizes(sizes),
                        null,
                        out,
                    ),
                    "display descriptor pool",
                )
                pool = out.get(0)
                check(
                    vkAllocateDescriptorSets(
                        device,
                        VkDescriptorSetAllocateInfo.calloc(stack)
                            .`sType$Default`()
                            .descriptorPool(pool)
                            .pSetLayouts(stack.longs(pipeline.layout)),
                        out,
                    ),
                    "display descriptor set",
                )
                val set = out.get(0)
                val views = longArrayOf(src.view(), dst.view(), glow)
                val writes = VkWriteDescriptorSet.calloc(count, stack)
                for (i in 0 until count) {
                    val info = VkDescriptorImageInfo.calloc(1, stack)
                    info.get(0).imageView(views[i]).imageLayout(VK_IMAGE_LAYOUT_GENERAL)
                    writes
                        .get(i)
                        .`sType$Default`()
                        .dstSet(set)
                        .dstBinding(i)
                        .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE)
                        .descriptorCount(1)
                        .pImageInfo(info)
                }
                vkUpdateDescriptorSets(device, writes, null)
                return DisplayDispatch(device, pipeline, pool, set)
            }
        } catch (failure: RuntimeException) {
            if (pool != 0L) {
                vkDestroyDescriptorPool(device, pool, null)
            }
            throw failure
        }
    }

    @JvmStatic
    fun close() {
        NativeBloom.close()
        for (item in pipelines.entries) {
            val device = item.key.device
            val p = item.value
            vkDestroyPipeline(device, p.pipeline, null)
            vkDestroyPipelineLayout(device, p.pipelineLayout, null)
            vkDestroyDescriptorSetLayout(device, p.layout, null)
        }
        pipelines.clear()
    }

    @JvmStatic
    fun source(mode: BloomSettings.Mode): String {
        val variant =
            when (mode) {
                BloomSettings.Mode.OFF -> 0
                BloomSettings.Mode.STANDARD -> 1
                BloomSettings.Mode.CONVOLUTION -> 2
            }
        return SOURCE.replace("#version 450", "#version 450\n#define BLOOM " + variant)
    }

    private fun create(device: VkDevice, mode: BloomSettings.Mode, count: Int): Pipeline {
        val compiler = shaderc_compiler_initialize()
        if (compiler == 0L) throw DisplayUnavailable("display shader compiler unavailable")
        var result = 0L
        var module = 0L
        var layout = 0L
        var pipelineLayout = 0L
        try {
            MemoryStack.stackPush().use { stack ->
                result =
                    shaderc_compile_into_spv(
                        compiler,
                        source(mode),
                        shaderc_compute_shader,
                        "rrDisplay.comp",
                        "main",
                        0L,
                    )
                if (
                    result == 0L ||
                        shaderc_result_get_compilation_status(result) !=
                            shaderc_compilation_status_success
                )
                    throw DisplayUnavailable(
                        if (result == 0L) "no display shader output"
                        else shaderc_result_get_error_message(result)
                    )
                val out = stack.mallocLong(1)
                check(
                    vkCreateShaderModule(
                        device,
                        VkShaderModuleCreateInfo.calloc(stack)
                            .`sType$Default`()
                            .pCode(shaderc_result_get_bytes(result)!!),
                        null,
                        out,
                    ),
                    "display shader module",
                )
                module = out.get(0)
                val bindings = VkDescriptorSetLayoutBinding.calloc(count, stack)
                for (i in 0 until count) {
                    bindings
                        .get(i)
                        .binding(i)
                        .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE)
                        .descriptorCount(1)
                        .stageFlags(VK_SHADER_STAGE_COMPUTE_BIT)
                }
                check(
                    vkCreateDescriptorSetLayout(
                        device,
                        VkDescriptorSetLayoutCreateInfo.calloc(stack)
                            .`sType$Default`()
                            .pBindings(bindings),
                        null,
                        out,
                    ),
                    "display descriptor layout",
                )
                layout = out.get(0)
                check(
                    vkCreatePipelineLayout(
                        device,
                        VkPipelineLayoutCreateInfo.calloc(stack)
                            .`sType$Default`()
                            .pSetLayouts(stack.longs(layout)),
                        null,
                        out,
                    ),
                    "display pipeline layout",
                )
                pipelineLayout = out.get(0)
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
                check(
                    vkCreateComputePipelines(device, 0L, pipe, null, out),
                    "display compute pipeline",
                )
                return Pipeline(layout, pipelineLayout, out.get(0))
            }
        } catch (failure: RuntimeException) {
            if (pipelineLayout != 0L) {
                vkDestroyPipelineLayout(device, pipelineLayout, null)
            }
            if (layout != 0L) {
                vkDestroyDescriptorSetLayout(device, layout, null)
            }
            throw failure
        } finally {
            if (module != 0L) {
                vkDestroyShaderModule(device, module, null)
            }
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
        if (result == VK_ERROR_DEVICE_LOST)
            throw IllegalStateException(operation + ": Vulkan device lost")
        if (result != VK_SUCCESS) throw DisplayUnavailable(operation + ": VkResult " + result)
    }

    private class DisplayUnavailable : RuntimeException {
        constructor(message: String?) : super(message) {}
    }
}
