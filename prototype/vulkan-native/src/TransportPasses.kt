package prism.primary

import java.util.ArrayList
import org.lwjgl.system.MemoryStack
import org.lwjgl.vulkan.*
import org.lwjgl.vulkan.VK10.*
import org.lwjgl.vulkan.VK11.*

/**
 * Prepasses run on the same queue as the consumer. Storage and pipelines are owned by the enclosing
 * PrimaryCompute, including in alternating RR slots.
 */
class TransportPasses {
    @JvmRecord data class Storage(val binding: Int, val bytes: Long, val buffer: Long)

    fun interface Allocator {
        fun allocate(bytes: Long, usage: Int): Long
    }

    fun interface Compiler {
        fun create(source: String, name: String): Long
    }

    private val width: Int
    private val height: Int
    private val tileSize: Int
    private val storage: MutableList<Storage> = ArrayList<TransportPasses.Storage>()
    private val definitions: String
    private val wave: Wavefront?
    private var visibility: Long = 0L
    private var prepare: Long = 0L
    private var feedback: Long = 0L
    private var spatial: Long = 0L
    private var train: Long = 0L
    private val feedbackEnabled: Boolean

    constructor(
        device: VkDevice,
        width: Int,
        height: Int,
        history: ReservoirLayout,
        emitters: Int,
        maxRange: Long,
        allocator: Allocator,
    ) {
        this.width = width
        this.height = height
        this.tileSize = history.tileSize
        val subgroup = subgroupAvailable(device)
        val pixels = width.toLong() * height
        // The 24-bit origin field names a fresh tile, a reactivated world
        // cell or a mutation. Direct and continuation seeds are separate.
        val tilesOnScreen =
            (Math.ceilDiv(width, tileSize)).toLong() * Math.ceilDiv(height, tileSize)
        val origins =
            tilesOnScreen * (if (TransportSettings.MCMC) 2 else 1) +
                (if (TransportSettings.PERSIST) WORLD_CELLS else 0)
        if (TransportSettings.PT && origins > (1L shl 24))
            throw IllegalArgumentException("PT sample origin exceeds 24 bits")
        val lineageSlots =
            if (TransportSettings.PT)
                origins * (if (TransportSettings.JOINT_PT && emitters > 0) 2 else 1)
            else 0L
        var worldWords =
            HEADER_WORDS + 2L * WORLD_CELLS * WORLD_WORDS + 4L * GRID_SAMPLES + 2L * lineageSlots
        feedbackEnabled = TransportSettings.NEE_AT && emitters > 0
        val nodes = if (feedbackEnabled) 2L * emitters - 1 else 0L
        val tiles = Math.ceilDiv(width, 8) * (Math.ceilDiv(height, 8)).toLong()
        if (feedbackEnabled) {
            worldWords += nodes + 8 * tiles + 2 * pixels
        }
        add(12, 4L * worldWords, maxRange, allocator)
        add(
            13,
            (if (TransportSettings.ADAPTIVE || TransportSettings.NEURAL) 64L else 32L) * pixels,
            maxRange,
            allocator,
        )
        wave =
            if (TransportSettings.WAVEFRONT) Wavefront(width, height, maxRange, subgroup, allocator)
            else null
        if (wave != null) {
            storage.add(wave.storage())
        }
        definitions =
            TransportSettings.combinedDefinitions(subgroup, emitters > 0) +
                history.definitions +
                (if (wave == null) "" else wave.definitions()) +
                (if (feedbackEnabled)
                    "#define PRISM_NEE_AT 1\n#define FEEDBACK_NODES " + nodes + "u\n"
                else "") +
                "#define WORLD_CELLS " +
                WORLD_CELLS +
                "u\n#define GRID_SAMPLES " +
                GRID_SAMPLES +
                "u\n#define DUPLICATION_SLOTS " +
                lineageSlots +
                "u\n#define HEADER_WORDS " +
                HEADER_WORDS +
                "u\n#define WORLD_WORDS " +
                WORLD_WORDS +
                "u\n#define RADIANCE_SLOT " +
                WORLD_CORE_WORDS +
                "u\n"
        System.out.printf(
            "PRISM_PASSES storageMiB=%.2f subgroup=%s features=%s%n",
            storage.stream().mapToLong(Storage::bytes).sum() / 1048576.0,
            subgroup,
            definitions.replace('\n', ' '),
        )
    }

    private fun add(binding: Int, bytes: Long, maxRange: Long, allocator: Allocator) {
        if (bytes > maxRange)
            throw IllegalArgumentException(
                "Transport binding " +
                    binding +
                    " needs " +
                    bytes +
                    " bytes, exceeding maxStorageBufferRange=" +
                    maxRange
            )
        storage.add(
            Storage(
                binding,
                bytes,
                allocator.allocate(
                    bytes,
                    VK_BUFFER_USAGE_STORAGE_BUFFER_BIT or VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                ),
            )
        )
    }

    fun storage(): MutableList<Storage> = storage

    fun specialize(source: String, pass: String): String {
        val start = source.indexOf('\n') + 1
        return source.substring(0, start) +
            definitions +
            "#define " +
            pass +
            " 1\n" +
            source.substring(start)
    }

    fun stripHeight(): Int = if (wave == null) height else wave.rows()

    fun traceStrip(cmd: VkCommandBuffer, y: Int, count: Int, stages: Int) {
        if (wave != null) {
            wave.record(cmd, y, count, stages)
        }
    }

    @Throws(java.io.IOException::class)
    fun compile(source: String, sdk: String?, compiler: Compiler) {
        visibility = compiler.create(specialize(source, "PASS_VISIBILITY"), "visibility.comp")
        prepare = compiler.create(specialize(source, "PASS_PREPARE"), "prepare-lighting.comp")
        if (feedbackEnabled) {
            feedback = compiler.create(specialize(source, "PASS_FEEDBACK"), "light-feedback.comp")
        }
        if (TransportSettings.SPATIAL) {
            spatial = compiler.create(specialize(source, "PASS_SPATIAL"), "spatial-candidates.comp")
        }
        if (wave != null) {
            val shading = if (sdk == null) source else SharcSources.query(source, sdk)
            wave.compile(source, shading, this, compiler)
        }
        if (TransportSettings.NEURAL) {
            train = compiler.create(specialize(source, "PASS_TRAIN"), "train-budget.comp")
        }
    }

    fun beforeTrace(cmd: VkCommandBuffer, reset: Boolean, stages: Int) {
        if (reset) {
            val world = storage.first()
            vkCmdFillBuffer(cmd, world.buffer, 0L, world.bytes, 0)
            memory(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, stages, VK_ACCESS_TRANSFER_WRITE_BIT)
        }
        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, visibility)
        vkCmdDispatch(cmd, (width + 7) / 8, (height + 7) / 8, 1)
        sync(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT)
        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, prepare)
        vkCmdDispatch(cmd, PREPARE_GROUPS, 1, 1)
        if (feedback != 0L) {
            sync(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT)
            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, feedback)
            vkCmdDispatch(cmd, (width + 7) / 8, (height + 7) / 8, 1)
        }
        if (spatial != 0L) {
            sync(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT)
            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, spatial)
            vkCmdDispatch(
                cmd,
                Math.ceilDiv(width, 8 * tileSize),
                Math.ceilDiv(height, 8 * tileSize),
                1,
            )
        }
        sync(cmd, stages)
    }

    fun afterTrace(cmd: VkCommandBuffer, stages: Int) {
        if (train != 0L) {
            memory(cmd, stages, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, VK_ACCESS_SHADER_WRITE_BIT)
            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, train)
            vkCmdDispatch(cmd, 1, 1, 1)
        }
    }

    companion object {
        private const val WORLD_CELLS: Int = 32768
        private val GRID_SAMPLES: Int = 16 * 16 * 16 * 4
        private const val PREPARE_GROUPS: Int = 1024
        private const val HEADER_WORDS: Int = 4096
        private const val WORLD_CORE_WORDS: Int = 22
        // Six FP16 RGB/weight pairs of words and four FP32 regression moments.
        private val WORLD_WORDS: Int =
            WORLD_CORE_WORDS + (if (TransportSettings.TWO_LEVEL) 16 else 0)

        private fun subgroupAvailable(device: VkDevice): Boolean {
            MemoryStack.stackPush().use { s ->
                val caps = VkPhysicalDeviceSubgroupProperties.calloc(s).`sType$Default`()
                vkGetPhysicalDeviceProperties2(
                    device.getPhysicalDevice(),
                    VkPhysicalDeviceProperties2.calloc(s).`sType$Default`().pNext(caps.address()),
                )
                val needed =
                    (VK_SUBGROUP_FEATURE_BASIC_BIT or VK_SUBGROUP_FEATURE_BALLOT_BIT) or
                        VK_SUBGROUP_FEATURE_SHUFFLE_BIT
                return (caps.supportedStages() and VK_SHADER_STAGE_COMPUTE_BIT) != 0 &&
                    (caps.supportedOperations() and needed) == needed &&
                    caps.subgroupSize() >= 4
            }
        }

        @JvmStatic
        fun sync(cmd: VkCommandBuffer, target: Int) {
            memory(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, target, VK_ACCESS_SHADER_WRITE_BIT)
        }

        private fun memory(cmd: VkCommandBuffer, source: Int, target: Int, access: Int) {
            MemoryStack.stackPush().use { s ->
                val barrier = VkMemoryBarrier.calloc(1, s)
                barrier
                    .get(0)
                    .`sType$Default`()
                    .srcAccessMask(access)
                    .dstAccessMask(VK_ACCESS_SHADER_READ_BIT or VK_ACCESS_SHADER_WRITE_BIT)
                vkCmdPipelineBarrier(cmd, source, target, 0, barrier, null, null)
            }
        }
    }
}
