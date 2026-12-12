package prism.primary;

import java.nio.ByteBuffer;
import java.util.List;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.vulkan.*;
import static org.lwjgl.vulkan.VK10.*;

/** GPU contents of one F2 capture. Each frame advances a single light/camera
 * iteration. The photo renderer owns the allocations and both pipelines. */
final class VcmPass {
    private static final int VERTEX_WORDS = 25;
    private static final int HASH_SIZE = 1 << 18;
    private final int width, height, paths, samples;
    private final List<TransportPasses.Storage> storage;
    private final String defines;
    private long lightPipeline;

    VcmPass(int width, int height, long maxRange, boolean subsurface, TransportPasses.Allocator allocator) {
        this.width = width;
        this.height = height;
        samples = Math.clamp(Integer.getInteger("prism.f2Samples", 16), 1, 4096);
        paths = 1 << Math.clamp(Integer.getInteger("prism.f2LightLog2", 17), 10, 20);
        float radius = Float.parseFloat(System.getProperty("prism.f2Radius", "0.125"));
        if (!(radius >= .001f && radius <= 4))
            throw new IllegalArgumentException("prism.f2Radius must be in [0.001, 4] blocks");
        long vertices = 8L * HASH_SIZE + 4L * VERTEX_WORDS * paths;
        long accumulation = 16L * width * height;
        if (Math.max(vertices, accumulation) > maxRange)
            throw new IllegalArgumentException("F2 buffer exceeds maxStorageBufferRange=" + maxRange);
        storage = List.of(
            new TransportPasses.Storage(17, vertices, allocator.allocate(vertices,
                VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT)),
            new TransportPasses.Storage(18, accumulation, allocator.allocate(accumulation, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT)));
        defines = (subsurface ? "#define PRISM_SSS 1\n" : "") + "#define PRISM_PHOTO 1\n#define VCM_PATHS " + paths + "u\n"
            + "#define VCM_RADIUS " + radius + "\n#define VCM_HASH_SIZE " + HASH_SIZE + "u\n"
            + "#define VCM_VERTEX_WORDS " + VERTEX_WORDS + "u\n";
        System.out.printf("PRISM_F2_VCM width=%d height=%d samples=%d paths=%d initialRadius=%s%n",
            width, height, samples, paths, radius);
    }

    List<TransportPasses.Storage> storage() { return storage; }
    int samples() { return samples; }

    String compile(String source, TransportPasses.Compiler compiler) {
        int start = source.indexOf('\n') + 1;
        String version = source.substring(0, start) + defines;
        lightPipeline = compiler.create(version + "#define PASS_VCM_LIGHT 1\n" + source.substring(start),
            "f2-light.comp");
        return version + "#define PASS_VCM_CAMERA 1\n" + source.substring(start);
    }

    void record(VkCommandBuffer cmd, long layout, long cameraPipeline, ByteBuffer camera, int iteration) {
        // Preserve the keypress pose. Neither the jitter nor the reservoir bank
        // from the interactive frame participates in the screenshot.
        camera.putFloat(28, (float)width / height);
        camera.putInt(96, samples).putInt(100, SamplePattern.jitter(iteration));
        camera.putInt(112, iteration).putInt(120, -1).putInt(124, 0);
        vkCmdPushConstants(cmd, layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, camera);
        try (var stack = MemoryStack.stackPush()) {
            var barrier = VkMemoryBarrier.calloc(1, stack);
            int compute = VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, transfer = VK_PIPELINE_STAGE_TRANSFER_BIT;
            int access = VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT;
            barrier.get(0).sType$Default().srcAccessMask(access).dstAccessMask(access | VK_ACCESS_TRANSFER_WRITE_BIT);
            vkCmdPipelineBarrier(cmd, compute, compute | transfer, 0, barrier, null, null);
            vkCmdFillBuffer(cmd, storage.getFirst().buffer(), 0, HASH_SIZE * 8L, 0);
            barrier.get(0).srcAccessMask(VK_ACCESS_TRANSFER_WRITE_BIT).dstAccessMask(access);
            vkCmdPipelineBarrier(cmd, transfer, compute, 0, barrier, null, null);
            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, lightPipeline);
            vkCmdDispatch(cmd, paths / 64, 1, 1);
            TransportPasses.sync(cmd, compute);
            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, cameraPipeline);
            vkCmdDispatch(cmd, (width + 7) / 8, (height + 7) / 8, 1);
        }
    }
}
