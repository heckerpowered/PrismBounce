package prism.primary;

import java.nio.ByteBuffer;
import java.util.List;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.vulkan.*;
import static org.lwjgl.vulkan.VK10.*;

/** One F2 capture. All strips of one iteration share the same photon map.
 * The photo renderer owns the allocations and pipelines. */
final class VcmPass {
    private static final int VERTEX_WORDS = 28;
    // Two levels of exclusive scan, each lane handles eight consecutive entries.
    private static final int BLOCK_SIZE = 64 * 8;
    private static final int HASH_SIZE = BLOCK_SIZE * BLOCK_SIZE;
    private final int width, height, paths, samples, stripHeight, stripsPerSample;
    private final List<TransportPasses.Storage> storage;
    private final String defines;
    private long lightPipeline, scanPipeline, topPipeline, scatterPipeline;

    VcmPass(int width, int height, long maxRange, boolean subsurface, TransportPasses.Allocator allocator) {
        this.width = width;
        this.height = height;
        samples = Math.clamp(Integer.getInteger("prism.f2Samples", 16), 1, 4096);
        int rows = Integer.getInteger("prism.f2Rows", 0);
        if (rows < 0) throw new IllegalArgumentException("prism.f2Rows cannot be negative");
        stripHeight = rows == 0 ? height : Math.min(height, Math.max(8, rows / 8 * 8));
        stripsPerSample = Math.ceilDiv(height, stripHeight);
        paths = 1 << Math.clamp(Integer.getInteger("prism.f2LightLog2", 17), 10, 20);
        float radius = Float.parseFloat(System.getProperty("prism.f2Radius", "0.125"));
        if (!(radius >= .001f && radius <= 4))
            throw new IllegalArgumentException("prism.f2Radius must be in [0.001, 4] blocks");
        int mergeLimit = Math.clamp(Integer.getInteger("prism.f2MergeLimit", 32), 1, 1024);
        // Counts, local offsets, block offsets, compact ID list and per-path records.
        long vertices = 4L * (2L * HASH_SIZE + BLOCK_SIZE + (VERTEX_WORDS + 1L) * paths);
        long accumulation = 16L * width * height;
        if (Math.max(vertices, accumulation) > maxRange)
            throw new IllegalArgumentException("F2 buffer exceeds maxStorageBufferRange=" + maxRange);
        storage = List.of(
            new TransportPasses.Storage(17, vertices, allocator.allocate(vertices,
                VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT)),
            new TransportPasses.Storage(18, accumulation, allocator.allocate(accumulation, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT)));
        defines = (subsurface ? "#define PRISM_SSS 1\n" : "") + "#define PRISM_PHOTO 1\n#define VCM_PATHS " + paths + "u\n"
            + "#define VCM_RADIUS " + radius + "\n#define VCM_HASH_SIZE " + HASH_SIZE + "u\n"
            + "#define VCM_VERTEX_WORDS " + VERTEX_WORDS + "u\n"
            + "#define VCM_BLOCK_SIZE " + BLOCK_SIZE + "u\n#define VCM_MERGE_LIMIT " + mergeLimit + "u\n";
        System.out.printf("PRISM_F2_VCM width=%d height=%d samples=%d rows=%d paths=%d initialRadius=%s mergeLimit=%d%n",
            width, height, samples, stripHeight, paths, radius, mergeLimit);
    }

    List<TransportPasses.Storage> storage() { return storage; }

    String compile(String source, TransportPasses.Compiler compiler) {
        lightPipeline = compiler.create(pass(source, "LIGHT"), "f2-light.comp");
        scanPipeline = compiler.create(pass(source, "SCAN"), "f2-scan.comp");
        topPipeline = compiler.create(pass(source, "TOP"), "f2-top.comp");
        scatterPipeline = compiler.create(pass(source, "SCATTER"), "f2-scatter.comp");
        return pass(source, "CAMERA");
    }

    private String pass(String source, String stage) {
        int start = source.indexOf('\n') + 1;
        return source.substring(0, start) + defines + "#define PASS_VCM_" + stage + " 1\n" + source.substring(start);
    }

    private static void dispatch(VkCommandBuffer cmd, long pipeline, int groups) {
        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline);
        vkCmdDispatch(cmd, groups, 1, 1);
        TransportPasses.sync(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT);
    }

    boolean record(VkCommandBuffer cmd, long layout, long cameraPipeline, ByteBuffer camera, int step) {
        int iteration = 1 + step / stripsPerSample;
        int firstRow = step % stripsPerSample * stripHeight;
        int rows = Math.min(height - firstRow, stripHeight);
        // Keep the keypress pose and use the jitter word for the strip offset.
        // Film and lens draws are indexed by the full pixel address and iteration.
        camera.putFloat(28, (float)width / height);
        // Preserve the sky code. A photo uses the full low half for its count.
        camera.putInt(96, (camera.getInt(96) & 0xffff0000) | samples).putInt(100, firstRow);
        camera.putInt(112, iteration).putInt(120, -1).putInt(124, 0);
        vkCmdPushConstants(cmd, layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, camera);
        if (firstRow == 0) buildPhotonMap(cmd);
        else TransportPasses.sync(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT);
        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, cameraPipeline);
        vkCmdDispatch(cmd, Math.ceilDiv(width, 8), Math.ceilDiv(rows, 8), 1);
        return iteration == samples && firstRow + rows == height;
    }

    private void buildPhotonMap(VkCommandBuffer cmd) {
        try (var stack = MemoryStack.stackPush()) {
            var barrier = VkMemoryBarrier.calloc(1, stack);
            int compute = VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, transfer = VK_PIPELINE_STAGE_TRANSFER_BIT;
            int access = VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT;
            barrier.get(0).sType$Default().srcAccessMask(access).dstAccessMask(access | VK_ACCESS_TRANSFER_WRITE_BIT);
            vkCmdPipelineBarrier(cmd, compute, compute | transfer, 0, barrier, null, null);
            vkCmdFillBuffer(cmd, storage.getFirst().buffer(), 0, HASH_SIZE * 4L, 0);
            barrier.get(0).srcAccessMask(VK_ACCESS_TRANSFER_WRITE_BIT).dstAccessMask(access);
            vkCmdPipelineBarrier(cmd, transfer, compute, 0, barrier, null, null);
            dispatch(cmd, lightPipeline, paths / 64);
            dispatch(cmd, scanPipeline, HASH_SIZE / BLOCK_SIZE);
            dispatch(cmd, topPipeline, 1);
            dispatch(cmd, scatterPipeline, paths / 64);
        }
    }
}
