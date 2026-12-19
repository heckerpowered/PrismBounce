package prism.primary

import java.nio.ByteBuffer
import org.lwjgl.system.MemoryStack
import org.lwjgl.vulkan.*
import org.lwjgl.vulkan.VK10.*

/**
 * One F2 capture. All strips of one iteration share the same photon map. The photo renderer owns
 * the allocations and pipelines.
 */
class VcmPass {
    private val width: Int
    private val height: Int
    private val paths: Int
    private val samples: Int
    private val stripHeight: Int
    private val stripsPerSample: Int
    private val storage: MutableList<TransportPasses.Storage>
    private val defines: String
    private var lightPipeline: Long = 0L
    private var scanPipeline: Long = 0L
    private var topPipeline: Long = 0L
    private var scatterPipeline: Long = 0L

    constructor(
        width: Int,
        height: Int,
        maxRange: Long,
        subsurface: Boolean,
        allocator: TransportPasses.Allocator,
    ) {
        this.width = width
        this.height = height
        samples = Math.clamp(Integer.getInteger("prism.f2Samples", 16).toLong(), 1, 4096)
        val rows = Integer.getInteger("prism.f2Rows", 0)
        if (rows < 0) throw IllegalArgumentException("prism.f2Rows cannot be negative")
        stripHeight = if (rows == 0) height else Math.min(height, Math.max(8, rows / 8 * 8))
        stripsPerSample = Math.ceilDiv(height, stripHeight)
        paths = (1 shl Math.clamp(Integer.getInteger("prism.f2LightLog2", 17).toLong(), 10, 20))
        val radius = java.lang.Float.parseFloat(System.getProperty("prism.f2Radius", "0.125"))
        if (!(radius >= 0.001f && radius <= 4))
            throw IllegalArgumentException("prism.f2Radius must be in [0.001, 4] blocks")
        val mergeLimit = Math.clamp(Integer.getInteger("prism.f2MergeLimit", 32).toLong(), 1, 1024)
        // Counts, local offsets, block offsets, compact ID list and per-path records.
        val vertices = 4L * (2L * HASH_SIZE + BLOCK_SIZE + (VERTEX_WORDS + 1L) * paths)
        val accumulation = 16L * width * height
        if (Math.max(vertices, accumulation) > maxRange)
            throw IllegalArgumentException("F2 buffer exceeds maxStorageBufferRange=" + maxRange)
        storage =
            java.util.List.of(
                TransportPasses.Storage(
                    17,
                    vertices,
                    allocator.allocate(
                        vertices,
                        VK_BUFFER_USAGE_STORAGE_BUFFER_BIT or VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                    ),
                ),
                TransportPasses.Storage(
                    18,
                    accumulation,
                    allocator.allocate(accumulation, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT),
                ),
            )
        defines =
            (if (subsurface) "#define PRISM_SSS 1\n" else "") +
                "#define PRISM_PHOTO 1\n#define VCM_PATHS " +
                paths +
                "u\n#define VCM_RADIUS " +
                radius +
                "\n#define VCM_HASH_SIZE " +
                HASH_SIZE +
                "u\n#define VCM_VERTEX_WORDS " +
                VERTEX_WORDS +
                "u\n#define VCM_BLOCK_SIZE " +
                BLOCK_SIZE +
                "u\n#define VCM_MERGE_LIMIT " +
                mergeLimit +
                "u\n"
        System.out.printf(
            "PRISM_F2_VCM width=%d height=%d samples=%d rows=%d paths=%d initialRadius=%s mergeLimit=%d%n",
            width,
            height,
            samples,
            stripHeight,
            paths,
            radius,
            mergeLimit,
        )
    }

    fun storage(): MutableList<TransportPasses.Storage> = storage

    fun compile(source: String, compiler: TransportPasses.Compiler): String {
        lightPipeline = compiler.create(pass(source, "LIGHT"), "f2-light.comp")
        scanPipeline = compiler.create(pass(source, "SCAN"), "f2-scan.comp")
        topPipeline = compiler.create(pass(source, "TOP"), "f2-top.comp")
        scatterPipeline = compiler.create(pass(source, "SCATTER"), "f2-scatter.comp")
        return pass(source, "CAMERA")
    }

    private fun pass(source: String, stage: String): String {
        val start = source.indexOf('\n') + 1
        return source.substring(0, start) +
            defines +
            "#define PASS_VCM_" +
            stage +
            " 1\n" +
            source.substring(start)
    }

    fun record(
        cmd: VkCommandBuffer,
        layout: Long,
        cameraPipeline: Long,
        camera: ByteBuffer,
        step: Int,
    ): Boolean {
        val iteration = 1 + step / stripsPerSample
        val firstRow = step % stripsPerSample * stripHeight
        val rows = Math.min(height - firstRow, stripHeight)
        // Keep the keypress pose and use the jitter word for the strip offset.
        // Film and lens draws are indexed by the full pixel address and iteration.
        camera.putFloat(28, width.toFloat() / height)
        // Preserve the sky code. A photo uses the full low half for its count.
        camera
            .putInt(96, (camera.getInt(96) and 0xffff0000u.toInt()) or samples)
            .putInt(100, firstRow)
        camera.putInt(112, iteration).putInt(120, -1).putInt(124, 0)
        vkCmdPushConstants(cmd, layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, camera)
        if (firstRow == 0) {
            buildPhotonMap(cmd)
        } else {
            TransportPasses.sync(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT)
        }
        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, cameraPipeline)
        vkCmdDispatch(cmd, Math.ceilDiv(width, 8), Math.ceilDiv(rows, 8), 1)
        return iteration == samples && firstRow + rows == height
    }

    private fun buildPhotonMap(cmd: VkCommandBuffer) {
        MemoryStack.stackPush().use { stack ->
            val barrier = VkMemoryBarrier.calloc(1, stack)
            val compute = VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT
            val transfer = VK_PIPELINE_STAGE_TRANSFER_BIT
            val access = VK_ACCESS_SHADER_READ_BIT or VK_ACCESS_SHADER_WRITE_BIT
            barrier
                .get(0)
                .`sType$Default`()
                .srcAccessMask(access)
                .dstAccessMask(access or VK_ACCESS_TRANSFER_WRITE_BIT)
            vkCmdPipelineBarrier(cmd, compute, compute or transfer, 0, barrier, null, null)
            vkCmdFillBuffer(cmd, storage.first().buffer, 0L, HASH_SIZE * 4L, 0)
            barrier.get(0).srcAccessMask(VK_ACCESS_TRANSFER_WRITE_BIT).dstAccessMask(access)
            vkCmdPipelineBarrier(cmd, transfer, compute, 0, barrier, null, null)
            dispatch(cmd, lightPipeline, paths / 64)
            dispatch(cmd, scanPipeline, HASH_SIZE / BLOCK_SIZE)
            dispatch(cmd, topPipeline, 1)
            dispatch(cmd, scatterPipeline, paths / 64)
        }
    }

    companion object {
        private const val VERTEX_WORDS: Int = 28
        // Two levels of exclusive scan, each lane handles eight consecutive entries.
        private val BLOCK_SIZE: Int = 64 * 8
        private val HASH_SIZE: Int = BLOCK_SIZE * BLOCK_SIZE

        private fun dispatch(cmd: VkCommandBuffer, pipeline: Long, groups: Int) {
            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline)
            vkCmdDispatch(cmd, groups, 1, 1)
            TransportPasses.sync(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT)
        }
    }
}
