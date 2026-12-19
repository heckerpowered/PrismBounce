package prism.primary

import org.lwjgl.system.MemoryStack
import org.lwjgl.vulkan.*
import org.lwjgl.vulkan.VK10.*

/**
 * Bounded compute queues for the new indirect paths of one strip. Each bounce consumes the whole
 * source queue before the next queue reuses that memory. Pipeline and buffer ownership stays with
 * PrimaryCompute.
 */
class Wavefront {
    private val width: Int
    private val rows: Int
    private val storage: TransportPasses.Storage
    private val definitions: String
    private val shade: LongArray
    private var initial: Long = 0L
    private var rayOffsets: Long = 0L
    private var materialOffsets: Long = 0L
    private var scatter: Long = 0L
    private var trace: Long = 0L

    constructor(
        width: Int,
        height: Int,
        maxRange: Long,
        subgroup: Boolean,
        allocator: TransportPasses.Allocator,
    ) {
        this.width = width
        val specialize = TransportSettings.option("materialShaders", true)
        val sort = TransportSettings.option("raySort", true)
        val persistent = TransportSettings.option("persistentThreads", true)
        val collect = subgroup && TransportSettings.option("subgroupQueue", true)
        shade = LongArray(if (specialize) 3 else 1)
        val groups = Math.clamp(Integer.getInteger("prism.waveGroups", 1024).toLong(), 1, 65535)
        val budget = Integer.getInteger("prism.waveMiB", 64)
        if (budget <= 0) throw IllegalArgumentException("waveMiB must be positive")
        val prefix = if (TransportSettings.HALF) 23 else 27
        val stride =
            prefix +
                (if (TransportSettings.GI && !TransportSettings.SPECTRAL) 6 else 0) +
                (if (TransportSettings.AREA) 7 else 0)
        // primary hit, film, aperture and correction
        // Two index queues, a single path slot per pixel, and five high bits
        // reserved for the bin ID while the item waits to be scattered.
        val words = Math.min(maxRange, budget * 1048576L) / 4
        val slots = Math.min(1L shl 27, (words - HEADER_WORDS) / (stride + 2))
        rows = if (slots >= width.toLong() * height) height else (slots / width / 8).toInt() * 8
        if (rows < 1) throw IllegalArgumentException("waveMiB cannot fit eight rows of paths")
        val capacity = width * rows
        val bytes = 4L * (HEADER_WORDS + (stride + 2).toLong() * capacity)
        val usage =
            (VK_BUFFER_USAGE_STORAGE_BUFFER_BIT or VK_BUFFER_USAGE_TRANSFER_DST_BIT) or
                VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT
        storage = TransportPasses.Storage(14, bytes, allocator.allocate(bytes, usage))
        val defs = StringBuilder("#define PRISM_WAVE 1\n")
        defs
            .append("#define WAVE_CAPACITY ")
            .append(capacity)
            .append("u\n")
            .append("#define WAVE_HEADER ")
            .append(HEADER_WORDS)
            .append("u\n")
            .append("#define WAVE_PREFIX ")
            .append(prefix)
            .append("u\n")
            .append("#define WAVE_STRIDE ")
            .append(stride)
            .append("u\n")
            .append("#define WAVE_GROUPS ")
            .append(groups)
            .append("u\n")
        TransportSettings.define(defs, "PRISM_SPECIALIZE", specialize)
        TransportSettings.define(defs, "PRISM_RAY_SORT", sort)
        TransportSettings.define(defs, "PRISM_SUBGROUP_QUEUE", collect)
        TransportSettings.define(defs, "PRISM_PERSISTENT_THREADS", persistent)
        definitions = defs.toString()
        System.out.printf(
            "PRISM_WAVEFRONT rows=%d slots=%d stateBytes=%d workers=%d queues=%d sort=%s subgroup=%s persistent=%s%n",
            rows,
            capacity,
            4 * stride,
            64 * groups,
            shade.size,
            sort,
            collect,
            persistent,
        )
    }

    fun rows(): Int = rows

    fun storage(): TransportPasses.Storage = storage

    fun definitions(): String = definitions

    fun compile(
        source: String,
        shadingSource: String,
        passes: TransportPasses,
        compiler: TransportPasses.Compiler,
    ) {
        initial =
            compiler.create(passes.specialize(source, "PASS_WAVE_INITIAL"), "wave-initial.comp")
        rayOffsets =
            compiler.create(
                passes.specialize(source, "PASS_WAVE_RAY_OFFSETS"),
                "wave-ray-offsets.comp",
            )
        materialOffsets =
            compiler.create(
                passes.specialize(source, "PASS_WAVE_MATERIAL_OFFSETS"),
                "wave-material-offsets.comp",
            )
        scatter =
            compiler.create(passes.specialize(source, "PASS_WAVE_SCATTER"), "wave-scatter.comp")
        trace = compiler.create(passes.specialize(source, "PASS_WAVE_TRACE"), "wave-trace.comp")
        shade[0] =
            compiler.create(
                passes.specialize(shadingSource, "PASS_WAVE_GENERAL"),
                "wave-general.comp",
            )
        if (shade.size > 1) {
            shade[1] =
                compiler.create(
                    passes.specialize(shadingSource, "PASS_WAVE_LAMBERT"),
                    "wave-lambert.comp",
                )
            shade[2] =
                compiler.create(
                    passes.specialize(shadingSource, "PASS_WAVE_ROUGH"),
                    "wave-rough.comp",
                )
        }
    }

    fun record(cmd: VkCommandBuffer, firstRow: Int, count: Int, consumers: Int) {
        // The last consumer can be a ray-generation shader. Wait for its
        // result reads before clearing the header and recycling the strip.
        memory(
            cmd,
            consumers or INDIRECT,
            VK_PIPELINE_STAGE_TRANSFER_BIT,
            QUEUE_ACCESS or INDIRECT_READ,
            VK_ACCESS_TRANSFER_WRITE_BIT,
        )
        vkCmdFillBuffer(cmd, storage.buffer, 0L, 4L, firstRow)
        vkCmdFillBuffer(cmd, storage.buffer, 4L, 4L * (HEADER_WORDS - 1), 0)
        memory(
            cmd,
            VK_PIPELINE_STAGE_TRANSFER_BIT,
            COMPUTE,
            VK_ACCESS_TRANSFER_WRITE_BIT,
            QUEUE_ACCESS,
        )
        bind(cmd, initial)
        vkCmdDispatch(cmd, (width + 7) / 8, (count + 7) / 8, 1)
        for (depth in 1..TransportSettings.MAX_BOUNCES) {
            compact(cmd, rayOffsets)
            dispatch(cmd, trace, ALL_DISPATCH)
            compact(cmd, materialOffsets)
            for (i in 0 until shade.size) {
                dispatch(cmd, shade[i], MATERIAL_DISPATCH + 12L * i)
            }
        }
        memory(cmd, COMPUTE, consumers, VK_ACCESS_SHADER_WRITE_BIT, QUEUE_ACCESS)
    }

    private fun compact(cmd: VkCommandBuffer, offsets: Long) {
        // The offset pass replaces the previous indirect commands. Its
        // consumers need DRAW_INDIRECT visibility as well as shader visibility.
        memory(cmd, COMPUTE or INDIRECT, COMPUTE, QUEUE_ACCESS or INDIRECT_READ, QUEUE_ACCESS)
        bind(cmd, offsets)
        vkCmdDispatch(cmd, 1, 1, 1)
        memory(
            cmd,
            COMPUTE,
            COMPUTE or INDIRECT,
            VK_ACCESS_SHADER_WRITE_BIT,
            QUEUE_ACCESS or INDIRECT_READ,
        )
        dispatch(cmd, scatter, ALL_DISPATCH)
        memory(cmd, COMPUTE, COMPUTE, QUEUE_ACCESS, QUEUE_ACCESS)
    }

    private fun dispatch(cmd: VkCommandBuffer, pipeline: Long, offset: Long) {
        bind(cmd, pipeline)
        vkCmdDispatchIndirect(cmd, storage.buffer, offset)
    }

    companion object {
        private const val HEADER_WORDS: Int = 96
        private val ALL_DISPATCH: Long = 4L * 4
        private val MATERIAL_DISPATCH: Long = 8L * 4
        private val COMPUTE: Int = VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT
        private val INDIRECT: Int = VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT
        private val QUEUE_ACCESS: Int = VK_ACCESS_SHADER_READ_BIT or VK_ACCESS_SHADER_WRITE_BIT
        private val INDIRECT_READ: Int = VK_ACCESS_INDIRECT_COMMAND_READ_BIT

        private fun bind(cmd: VkCommandBuffer, pipeline: Long) {
            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline)
        }

        private fun memory(
            cmd: VkCommandBuffer,
            src: Int,
            dst: Int,
            srcAccess: Int,
            dstAccess: Int,
        ) {
            MemoryStack.stackPush().use { stack ->
                val barrier = VkMemoryBarrier.calloc(1, stack)
                barrier.get(0).`sType$Default`().srcAccessMask(srcAccess).dstAccessMask(dstAccess)
                vkCmdPipelineBarrier(cmd, src, dst, 0, barrier, null, null)
            }
        }
    }
}
