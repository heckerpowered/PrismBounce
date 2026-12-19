package prism.primary

import java.io.IOException
import java.nio.IntBuffer
import java.nio.charset.StandardCharsets
import org.lwjgl.system.MemoryStack
import org.lwjgl.vulkan.VK10.*
import org.lwjgl.vulkan.VkCommandBuffer

/**
 * Builds the static PBE1 hierarchy once per uploaded scene. The frame and screenshot shaders read
 * exactly the same node layout as the CPU builder.
 */
class GpuLightTree {
    private val count: Int
    private val padded: Int
    private val pipeline: Long

    @Throws(IOException::class)
    constructor(count: Int, compiler: TransportPasses.Compiler) {
        this.count = count
        padded = if (count == 1) 1 else (Integer.highestOneBit(count - 1) shl 1)
        GpuLightTree::class.java.getResourceAsStream("/transport/light_tree.comp").use { input ->
            if (input == null) throw IOException("Missing GPU light tree shader")
            pipeline =
                compiler.create(
                    String(input.readAllBytes(), StandardCharsets.UTF_8),
                    "light-tree.comp",
                )
        }
        System.out.printf("PRISM_LIGHT_TREE build=gpu emitters=%d padded=%d%n", count, padded)
    }

    fun record(cmd: VkCommandBuffer, set: Long, layout: Long, shaderStages: Int, consumers: Int) {
        MemoryStack.stackPush().use { stack ->
            vkCmdBindDescriptorSets(
                cmd,
                VK_PIPELINE_BIND_POINT_COMPUTE,
                layout,
                0,
                stack.longs(set),
                null as IntBuffer?,
            )
            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline)
            val args = stack.ints(0, count, padded, 0, 0)
            if (count > 1) {
                dispatch(cmd, layout, shaderStages, args, padded)
                args.put(0, 1)
                var span = 2
                while (span <= padded) {
                    var stride = span / 2
                    while (stride > 0) {
                        args.put(3, span).put(4, stride)
                        dispatch(cmd, layout, shaderStages, args, padded)
                        stride /= 2
                    }
                    span *= 2
                }
            }
            args.put(0, 2)
            dispatch(cmd, layout, shaderStages, args, count)
            args.put(0, 3)
            var level = padded / 2
            while (level > 0) {
                args.put(3, level)
                dispatch(cmd, layout, shaderStages, args, level)
                level /= 2
            }
            TransportPasses.sync(cmd, consumers)
        }
    }

    companion object {
        private fun dispatch(
            cmd: VkCommandBuffer,
            layout: Long,
            stages: Int,
            args: IntBuffer,
            jobs: Int,
        ) {
            vkCmdPushConstants(cmd, layout, stages, 0, args)
            vkCmdDispatch(cmd, Math.min(65535, Math.ceilDiv(jobs, 64)), 1, 1)
            TransportPasses.sync(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT)
        }
    }
}
