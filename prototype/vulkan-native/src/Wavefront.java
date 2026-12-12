package prism.primary;

import org.lwjgl.system.MemoryStack;
import org.lwjgl.vulkan.*;
import static org.lwjgl.vulkan.VK10.*;

/** Bounded compute queues for the new indirect paths of one strip.
 * Each bounce consumes the whole source queue before the next queue reuses
 * that memory. Pipeline and buffer ownership stays with PrimaryCompute. */
final class Wavefront {
    private static final int HEADER_WORDS = 96;
    private static final long ALL_DISPATCH = 4L * 4;
    private static final long MATERIAL_DISPATCH = 8L * 4;
    private static final int COMPUTE = VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT;
    private static final int INDIRECT = VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT;
    private static final int QUEUE_ACCESS = VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT;
    private static final int INDIRECT_READ = VK_ACCESS_INDIRECT_COMMAND_READ_BIT;

    private final int width, rows;
    private final TransportPasses.Storage storage;
    private final String definitions;
    private final long[] shade;
    private long initial, rayOffsets, materialOffsets, scatter, trace;

    Wavefront(int width, int height, long maxRange, boolean subgroup, TransportPasses.Allocator allocator) {
        this.width = width;
        boolean specialize = TransportSettings.option("materialShaders", true);
        boolean sort = TransportSettings.option("raySort", true);
        boolean persistent = TransportSettings.option("persistentThreads", true);
        boolean collect = subgroup && TransportSettings.option("subgroupQueue", true);
        shade = new long[specialize ? 3 : 1];
        int groups = Math.clamp(Integer.getInteger("prism.waveGroups", 1024), 1, 65535);
        int budget = Integer.getInteger("prism.waveMiB", 64);
        if (budget <= 0) throw new IllegalArgumentException("waveMiB must be positive");
        int prefix = TransportSettings.HALF ? 23 : 27;
        int stride = prefix + (TransportSettings.GI && !TransportSettings.SPECTRAL ? 6 : 0)
            + (TransportSettings.AREA ? 7 : 0); // primary hit, film, aperture and correction
        // Two index queues, a single path slot per pixel, and five high bits
        // reserved for the bin ID while the item waits to be scattered.
        long words = Math.min(maxRange, budget * 1048576L) / 4;
        long slots = Math.min(1L << 27, (words - HEADER_WORDS) / (stride + 2));
        rows = slots >= (long)width * height ? height : (int)(slots / width / 8) * 8;
        if (rows < 1) throw new IllegalArgumentException("waveMiB cannot fit eight rows of paths");
        int capacity = width * rows;
        long bytes = 4L * (HEADER_WORDS + (long)(stride + 2) * capacity);
        int usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT | VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT;
        storage = new TransportPasses.Storage(14, bytes, allocator.allocate(bytes, usage));
        var defs = new StringBuilder("#define PRISM_WAVE 1\n");
        defs.append("#define WAVE_CAPACITY ").append(capacity).append("u\n")
            .append("#define WAVE_HEADER ").append(HEADER_WORDS).append("u\n")
            .append("#define WAVE_PREFIX ").append(prefix).append("u\n")
            .append("#define WAVE_STRIDE ").append(stride).append("u\n")
            .append("#define WAVE_GROUPS ").append(groups).append("u\n");
        TransportSettings.define(defs, "PRISM_SPECIALIZE", specialize);
        TransportSettings.define(defs, "PRISM_RAY_SORT", sort);
        TransportSettings.define(defs, "PRISM_SUBGROUP_QUEUE", collect);
        TransportSettings.define(defs, "PRISM_PERSISTENT_THREADS", persistent);
        definitions = defs.toString();
        System.out.printf("PRISM_WAVEFRONT rows=%d slots=%d stateBytes=%d workers=%d queues=%d sort=%s subgroup=%s persistent=%s%n",
            rows, capacity, 4 * stride, 64 * groups, shade.length, sort, collect, persistent);
    }

    int rows() { return rows; }
    TransportPasses.Storage storage() { return storage; }
    String definitions() { return definitions; }

    void compile(String source, String shadingSource, TransportPasses passes, TransportPasses.Compiler compiler) {
        initial = compiler.create(passes.specialize(source, "PASS_WAVE_INITIAL"), "wave-initial.comp");
        rayOffsets = compiler.create(passes.specialize(source, "PASS_WAVE_RAY_OFFSETS"), "wave-ray-offsets.comp");
        materialOffsets = compiler.create(passes.specialize(source, "PASS_WAVE_MATERIAL_OFFSETS"), "wave-material-offsets.comp");
        scatter = compiler.create(passes.specialize(source, "PASS_WAVE_SCATTER"), "wave-scatter.comp");
        trace = compiler.create(passes.specialize(source, "PASS_WAVE_TRACE"), "wave-trace.comp");
        shade[0] = compiler.create(passes.specialize(shadingSource, "PASS_WAVE_GENERAL"), "wave-general.comp");
        if (shade.length > 1) {
            shade[1] = compiler.create(passes.specialize(shadingSource, "PASS_WAVE_LAMBERT"), "wave-lambert.comp");
            shade[2] = compiler.create(passes.specialize(shadingSource, "PASS_WAVE_ROUGH"), "wave-rough.comp");
        }
    }

    void record(VkCommandBuffer cmd, int firstRow, int count, int consumers) {
        // The last consumer can be a ray-generation shader. Wait for its
        // result reads before clearing the header and recycling the strip.
        memory(cmd, consumers | INDIRECT, VK_PIPELINE_STAGE_TRANSFER_BIT, QUEUE_ACCESS | INDIRECT_READ,
            VK_ACCESS_TRANSFER_WRITE_BIT);
        vkCmdFillBuffer(cmd, storage.buffer(), 0, 4, firstRow);
        vkCmdFillBuffer(cmd, storage.buffer(), 4, 4L * (HEADER_WORDS - 1), 0);
        memory(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, COMPUTE, VK_ACCESS_TRANSFER_WRITE_BIT, QUEUE_ACCESS);
        bind(cmd, initial);
        vkCmdDispatch(cmd, (width + 7) / 8, (count + 7) / 8, 1);
        for (int depth = 1; depth <= TransportSettings.MAX_BOUNCES; depth++) {
            compact(cmd, rayOffsets);
            dispatch(cmd, trace, ALL_DISPATCH);
            compact(cmd, materialOffsets);
            for (int i = 0; i < shade.length; i++)
                dispatch(cmd, shade[i], MATERIAL_DISPATCH + 12L * i);
        }
        memory(cmd, COMPUTE, consumers, VK_ACCESS_SHADER_WRITE_BIT, QUEUE_ACCESS);
    }

    private void compact(VkCommandBuffer cmd, long offsets) {
        // The offset pass replaces the previous indirect commands. Its
        // consumers need DRAW_INDIRECT visibility as well as shader visibility.
        memory(cmd, COMPUTE | INDIRECT, COMPUTE, QUEUE_ACCESS | INDIRECT_READ, QUEUE_ACCESS);
        bind(cmd, offsets);
        vkCmdDispatch(cmd, 1, 1, 1);
        memory(cmd, COMPUTE, COMPUTE | INDIRECT, VK_ACCESS_SHADER_WRITE_BIT, QUEUE_ACCESS | INDIRECT_READ);
        dispatch(cmd, scatter, ALL_DISPATCH);
        memory(cmd, COMPUTE, COMPUTE, QUEUE_ACCESS, QUEUE_ACCESS);
    }

    private void dispatch(VkCommandBuffer cmd, long pipeline, long offset) {
        bind(cmd, pipeline);
        vkCmdDispatchIndirect(cmd, storage.buffer(), offset);
    }

    private static void bind(VkCommandBuffer cmd, long pipeline) {
        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline);
    }

    private static void memory(VkCommandBuffer cmd, int src, int dst, int srcAccess, int dstAccess) {
        try (var stack = MemoryStack.stackPush()) {
            var barrier = VkMemoryBarrier.calloc(1, stack);
            barrier.get(0).sType$Default().srcAccessMask(srcAccess).dstAccessMask(dstAccess);
            vkCmdPipelineBarrier(cmd, src, dst, 0, barrier, null, null);
        }
    }
}
