package prism.primary;

import java.io.IOException;
import java.nio.IntBuffer;
import java.nio.charset.StandardCharsets;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.vulkan.VkCommandBuffer;
import static org.lwjgl.vulkan.VK10.*;

/** Builds the static PBE1 hierarchy once per uploaded scene. The frame and
 * screenshot shaders read exactly the same node layout as the CPU builder. */
final class GpuLightTree {
    private final int count, padded;
    private final long pipeline;

    GpuLightTree(int count, TransportPasses.Compiler compiler) throws IOException {
        this.count = count;
        padded = count == 1 ? 1 : Integer.highestOneBit(count - 1) << 1;
        try (var input = GpuLightTree.class.getResourceAsStream("/transport/light_tree.comp")) {
            if (input == null) throw new IOException("Missing GPU light tree shader");
            pipeline = compiler.create(new String(input.readAllBytes(), StandardCharsets.UTF_8), "light-tree.comp");
        }
        System.out.printf("PRISM_LIGHT_TREE build=gpu emitters=%d padded=%d%n", count, padded);
    }

    void record(VkCommandBuffer cmd, long set, long layout, int shaderStages, int consumers) {
        try (var stack = MemoryStack.stackPush()) {
            vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, layout, 0, stack.longs(set), (IntBuffer)null);
            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline);
            var args = stack.ints(0, count, padded, 0, 0);
            if (count > 1) {
                dispatch(cmd, layout, shaderStages, args, padded);
                args.put(0, 1);
                for (int span = 2; span <= padded; span *= 2) {
                    for (int stride = span / 2; stride > 0; stride /= 2) {
                        args.put(3, span).put(4, stride);
                        dispatch(cmd, layout, shaderStages, args, padded);
                    }
                }
            }
            args.put(0, 2);
            dispatch(cmd, layout, shaderStages, args, count);
            args.put(0, 3);
            for (int level = padded / 2; level > 0; level /= 2) {
                args.put(3, level);
                dispatch(cmd, layout, shaderStages, args, level);
            }
            TransportPasses.sync(cmd, consumers);
        }
    }

    private static void dispatch(VkCommandBuffer cmd, long layout, int stages, IntBuffer args, int jobs) {
        vkCmdPushConstants(cmd, layout, stages, 0, args);
        vkCmdDispatch(cmd, Math.min(65535, Math.ceilDiv(jobs, 64)), 1, 1);
        TransportPasses.sync(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT);
    }
}
