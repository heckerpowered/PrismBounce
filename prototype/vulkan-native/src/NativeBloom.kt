package prism.primary

import java.io.IOException
import java.nio.IntBuffer
import java.nio.charset.StandardCharsets
import java.util.*
import me.snowmii.dlss.api.ImageBinding
import org.lwjgl.system.MemoryStack
import org.lwjgl.util.shaderc.Shaderc.*
import org.lwjgl.vulkan.*
import org.lwjgl.vulkan.VK10.*

/**
 * Render-thread-owned optional bloom graphs. Frame leases retire them through the native renderer's
 * fences.
 */
object NativeBloom {
    private val LOG: System.Logger = System.getLogger(NativeBloom::class.java.name)
    private const val LANES: Int = 128
    private const val PUSH_BYTES: Int = 32
    private val LIVE_BUDGET: Long = 512L shl 20
    private const val THRESHOLD: Float = 1f
    private val WIDTHS: FloatArray = floatArrayOf(0.3f, 1f, 2f, 10f, 30f, 64f)
    private val WEIGHTS: FloatArray = floatArrayOf(0.3465f, 0.138f, 0.1176f, 0.066f, 0.066f, 0.061f)
    private val ZERO: FloatArray = FloatArray(8)
    private val live: MutableSet<Graph> = HashSet<NativeBloom.Graph>()
    private var exposure: Graph? = null
    private var current: Graph? = null
    private var exposureUnavailable: Boolean = false
    private var selected: BloomSettings.Mode = BloomSettings.Mode.OFF
    private var retryAfter: Long = 0L
    private var lastStatus: String = "OFF"
    private var device: VkDevice? = null
    private var width: Int = 0
    private var height: Int = 0
    private var allocatedBytes: Long = 0L

    internal enum class Work {
        STANDARD,
        CONVOLUTION,
        LOCAL_EXPOSURE,
    }

    @JvmRecord
    internal data class Surface(
        val width: Int,
        val height: Int,
        val image: Long,
        val memory: Long,
        val view: Long,
        val bytes: Long,
    )

    @JvmRecord
    internal data class Pipeline(
        val descriptors: Long,
        val layout: Long,
        val pipeline: Long,
        val count: Int,
    )

    @JvmRecord
    internal data class Pass(
        val pipeline: Pipeline,
        val set: Long,
        val x: Int,
        val y: Int,
        val constants: FloatArray,
        val externalViews: LongArray?,
    ) {
        fun dynamic(): Boolean = externalViews != null
    }

    @JvmRecord internal data class Dispatch(val pass: Pass, val descriptor: Long)

    class Frame : AutoCloseable {
        private val graph: Graph
        private val pool: Long
        private val dispatches: MutableList<Dispatch>
        private var closed: Boolean = false

        internal constructor(graph: Graph, pool: Long, dispatches: MutableList<Dispatch>) {
            this.graph = graph
            this.pool = pool
            this.dispatches = dispatches
        }

        fun outputView(): Long = graph.output.view

        fun outputBinding(): ImageBinding =
            ImageBinding(graph.output.view, graph.output.image, graph.outputFormat())

        fun record(cmd: VkCommandBuffer) {
            MemoryStack.stackPush().use { stack ->
                if (!graph.initialized) {
                    val begin = VkImageMemoryBarrier.calloc(graph.images.size, stack)
                    for (i in 0 until graph.images.size) {
                        begin
                            .get(i)
                            .`sType$Default`()
                            .oldLayout(VK_IMAGE_LAYOUT_UNDEFINED)
                            .newLayout(VK_IMAGE_LAYOUT_GENERAL)
                            .srcQueueFamilyIndex(VK_QUEUE_FAMILY_IGNORED)
                            .dstQueueFamilyIndex(VK_QUEUE_FAMILY_IGNORED)
                            .dstAccessMask(VK_ACCESS_SHADER_READ_BIT or VK_ACCESS_SHADER_WRITE_BIT)
                            .image(graph.images.get(i).image)
                            .subresourceRange()
                            .set(VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1)
                    }
                    vkCmdPipelineBarrier(
                        cmd,
                        VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                        VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                        0,
                        null,
                        null,
                        begin,
                    )
                }
                barrier(
                    cmd,
                    stack,
                    VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                    VK_ACCESS_MEMORY_READ_BIT or VK_ACCESS_MEMORY_WRITE_BIT,
                )
                for (dispatch in dispatches) {
                    val pass = dispatch.pass
                    val pipeline = pass.pipeline
                    val push = stack.malloc(PUSH_BYTES)
                    for (value in pass.constants) {
                        push.putFloat(value)
                    }
                    push.flip()
                    vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline.pipeline)
                    vkCmdBindDescriptorSets(
                        cmd,
                        VK_PIPELINE_BIND_POINT_COMPUTE,
                        pipeline.layout,
                        0,
                        stack.longs(dispatch.descriptor),
                        null as IntBuffer?,
                    )
                    vkCmdPushConstants(cmd, pipeline.layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, push)
                    vkCmdDispatch(cmd, pass.x, pass.y, 1)
                    barrier(
                        cmd,
                        stack,
                        VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                        VK_ACCESS_SHADER_WRITE_BIT,
                    )
                }
                if (!graph.initialized && graph.work == Work.LOCAL_EXPOSURE) {
                    LOG.log(
                        System.Logger.Level.INFO,
                        "PrismBounce Local Exposure: ACTIVE native " +
                            graph.width +
                            "x" +
                            graph.height +
                            " before Bloom",
                    )
                }
                graph.initialized = true
            }
        }

        override fun close() {
            if (closed) return
            closed = true
            vkDestroyDescriptorPool(graph.device, pool, null)
            graph.frameCount--
            graph.disposeIfRetired()
        }
    }

    @JvmStatic fun status(): String = lastStatus

    @JvmStatic
    fun reportActive(mode: BloomSettings.Mode) {
        val graph = current
        if (mode == BloomSettings.Mode.CONVOLUTION && graph != null && graph.tileCount > 0) {
            report(
                "CONVOLUTION (native " +
                    graph.width +
                    "x" +
                    graph.height +
                    ", " +
                    graph.tileCount +
                    " overlap-save tiles, FFT " +
                    graph.tileFft +
                    ", halo " +
                    FogGlowKernel.RADIUS_PIXELS +
                    ", " +
                    graph.normal.size +
                    " dispatches)",
                false,
            )
        } else {
            report(mode.name, false)
        }
    }

    @JvmStatic
    fun reportDisplayFallback(mode: BloomSettings.Mode, width: Int, height: Int, reason: String?) {
        retryAfter = System.nanoTime() + 2_000_000_000L
        report(
            "OFF (" +
                mode +
                " display unavailable at " +
                width +
                "x" +
                height +
                ": " +
                reason +
                ")",
            true,
        )
    }

    /** No commands have been recorded when this method declines bloom. */
    @JvmStatic
    fun prepare(
        requestedDevice: VkDevice,
        source: ImageBinding,
        w: Int,
        h: Int,
        mode: BloomSettings.Mode,
    ): Frame? {
        if (device !== requestedDevice || width != w || height != h || selected !== mode) {
            retireCurrent()
            device = requestedDevice
            width = w
            height = h
            selected = mode
            retryAfter = 0L
        }
        if (mode == BloomSettings.Mode.OFF) {
            report("OFF", false)
            return null
        }
        if (retryAfter != 0L && System.nanoTime() - retryAfter < 0) return null
        try {
            val graph =
                current
                    ?: run {
                        val work =
                            if (mode == BloomSettings.Mode.CONVOLUTION) Work.CONVOLUTION
                            else Work.STANDARD
                        val created = Graph(requestedDevice, w, h, work)
                        current = created
                        live.add(created)
                        created
                    }
            return graph.prepare(source.view())
        } catch (unavailable: BloomUnavailable) {
            retryAfter = System.nanoTime() + 2_000_000_000L
            report(
                "OFF (" +
                    mode +
                    " unavailable at " +
                    w +
                    "x" +
                    h +
                    ": " +
                    unavailable.message +
                    ")",
                true,
            )
            return null
        }
    }

    // Uses the same compute image lifetime, descriptors and fence retirement as Bloom.
    @JvmStatic
    fun prepareLocalExposure(device: VkDevice, source: ImageBinding, w: Int, h: Int): Frame? {
        if (!java.lang.Boolean.getBoolean("prism.localExposure")) return null
        val existing = exposure
        if (
            existing != null &&
                (existing.device !== device || existing.width != w || existing.height != h)
        ) {
            retireExposure()
        }
        if (exposureUnavailable) return null
        try {
            val graph =
                exposure
                    ?: Graph(device, w, h, Work.LOCAL_EXPOSURE).also {
                        exposure = it
                        live.add(it)
                    }
            return graph.prepare(source.view())
        } catch (failure: BloomUnavailable) {
            exposureUnavailable = true
            retireExposure()
            LOG.log(
                System.Logger.Level.WARNING,
                "PrismBounce Local Exposure unavailable: " + failure.message,
            )
            return null
        }
    }

    private fun retireExposure() {
        val old = exposure ?: return
        exposure = null
        old.retired = true
        old.disposeIfRetired()
    }

    private fun report(value: String, warning: Boolean) {
        if (value.equals(lastStatus)) return
        lastStatus = value
        LOG.log(
            if (warning) System.Logger.Level.WARNING else System.Logger.Level.INFO,
            "PrismBounce Bloom: {0}",
            value,
        )
    }

    private fun retireCurrent() {
        val old = current
        current = null
        if (old != null) {
            old.retired = true
            old.disposeIfRetired()
        }
    }

    @JvmStatic
    fun close() {
        retireCurrent()
        retireExposure()
        exposureUnavailable = false
        // PrimaryWorld waits the device idle, then drains frame leases before calling
        // RrDisplay.close().
        device = null
        height = 0
        width = height
        retryAfter = 0L
        lastStatus = "OFF (no native RR frame)"
        if (!live.isEmpty()) {
            LOG.log(
                System.Logger.Level.WARNING,
                "PrismBounce Bloom closed with pending render leases",
            )
        }
    }

    internal class Graph {
        @JvmField val device: VkDevice
        @JvmField val width: Int
        @JvmField val height: Int
        @JvmField val maxX: Int
        @JvmField val maxY: Int
        @JvmField val work: Work
        @JvmField val images: MutableList<Surface> = ArrayList<NativeBloom.Surface>()
        @JvmField
        val pipelines: MutableMap<String, Pipeline> = HashMap<String, NativeBloom.Pipeline>()
        @JvmField val normal: MutableList<Pass> = ArrayList<NativeBloom.Pass>()
        @JvmField val initial: MutableList<Pass> = ArrayList<NativeBloom.Pass>()
        @JvmField val descriptors: Long
        lateinit var output: Surface
        @JvmField var initialized: Boolean = false
        @JvmField var retired: Boolean = false
        @JvmField var frameCount: Int = 0
        @JvmField var tileCount: Int = 0
        @JvmField var tileFft: Int = 0

        constructor(device: VkDevice, w: Int, h: Int, work: Work) {
            this.device = device
            this.width = w
            this.height = h
            this.work = work
            MemoryStack.stackPush().use { stack ->
                val props = VkPhysicalDeviceProperties.calloc(stack)
                vkGetPhysicalDeviceProperties(device.getPhysicalDevice(), props)
                val lim = props.limits()
                maxX = lim.maxComputeWorkGroupCount(0)
                maxY = lim.maxComputeWorkGroupCount(1)
                val localExposure = work == Work.LOCAL_EXPOSURE
                val convolution = work == Work.CONVOLUTION
                val fft = if (convolution) fftExtent(w, h) else 0
                if (
                    w < 1 ||
                        h < 1 ||
                        Math.max(w, h) > lim.maxImageDimension2D() ||
                        lim.maxComputeWorkGroupInvocations() < LANES ||
                        lim.maxComputeWorkGroupSize(0) < LANES ||
                        lim.maxComputeWorkGroupSize(1) < 8 ||
                        lim.maxPerStageDescriptorStorageImages() <
                            (if ((convolution || localExposure)) 4 else 3) ||
                        lim.maxDescriptorSetStorageImages() <
                            (if ((convolution || localExposure)) 4 else 3) ||
                        lim.maxComputeSharedMemorySize() <
                            (if (convolution) 16 * fft else (if (localExposure) 16384 else 12288))
                )
                    throw BloomUnavailable("insufficient compute or image limits")
                requireStorage(stack, VK_FORMAT_R16G16B16A16_SFLOAT)
                if (convolution || localExposure) {
                    requireStorage(stack, VK_FORMAT_R32G32B32A32_SFLOAT)
                }
                descriptors = createPool(device, 32, 96)
                try {
                    if (localExposure) {
                        localExposure()
                    } else if (convolution) {
                        convolution(fft)
                    } else {
                        standard()
                    }
                } catch (failure: RuntimeException) {
                    dispose()
                    throw failure
                }
            }
        }

        private fun requireStorage(stack: MemoryStack, format: Int) {
            val info = VkFormatProperties.calloc(stack)
            vkGetPhysicalDeviceFormatProperties(device.getPhysicalDevice(), format, info)
            if ((info.optimalTilingFeatures() and VK_FORMAT_FEATURE_STORAGE_IMAGE_BIT) == 0)
                throw BloomUnavailable("storage image format " + format + " unavailable")
        }

        fun outputFormat(): Int =
            if (work == Work.CONVOLUTION) VK_FORMAT_R32G32B32A32_SFLOAT
            else VK_FORMAT_R16G16B16A16_SFLOAT

        private fun localExposure() {
            val fw = (width + 3) / 4
            val fh = (height + 3) / 4
            val field = floatSurface(fw, fh)
            val grid = floatSurface(((fw + 63) / 64) * 32, (fh + 63) / 64)
            val reduced = halfSurface((fw + 7) / 8, (fh + 7) / 8)
            val radius = Math.clamp(reduced.width * 50f * 0.005f, 0.0001f, 127f)
            val horizontal =
                halfSurface(if (radius >= 7) half(reduced.width) else reduced.width, reduced.height)
            val blurred = halfSurface(reduced.width, reduced.height)
            output = halfSurface(width, height)
            add(
                normal,
                "local_meter",
                tiles(field.width),
                tiles(field.height),
                ZERO,
                longArrayOf(0, field.view),
            )
            add(
                normal,
                "local_bilateral",
                grid.width / 32,
                grid.height,
                ZERO,
                longArrayOf(field.view, grid.view),
            )
            add(
                normal,
                "local_blur_setup",
                tiles(reduced.width),
                tiles(reduced.height),
                ZERO,
                longArrayOf(field.view, reduced.view),
            )
            add(
                normal,
                "local_blur",
                tiles(horizontal.width),
                tiles(horizontal.height),
                floatArrayOf(1f, radius, 0f, 0f, 0f, 0f, 0f, 0f),
                longArrayOf(reduced.view, horizontal.view),
            )
            add(
                normal,
                "local_blur",
                tiles(blurred.width),
                tiles(blurred.height),
                floatArrayOf(0f, radius, 0f, 0f, 0f, 0f, 0f, 0f),
                longArrayOf(horizontal.view, blurred.view),
            )
            add(
                normal,
                "local_apply",
                tiles(output.width),
                tiles(output.height),
                floatArrayOf(0.8f, 0.8f, 1f, 0.6f, 0f, 0f, 0f, 0f),
                longArrayOf(0, grid.view, blurred.view, output.view),
            )
        }

        private fun standard() {
            val half = halfSurface(half(width), half(height))
            val setup = halfSurface(half.width, half.height)
            output = halfSurface(width, height)
            val levels = arrayOfNulls<NativeBloom.Surface>(6)
            val horizontal = arrayOfNulls<NativeBloom.Surface>(6)
            val combined = arrayOfNulls<NativeBloom.Surface>(6)
            var input = setup
            addFlat("bloom_downsample", half, ZERO, longArrayOf(0, half.view))
            addFlat(
                "bloom_setup",
                setup,
                floatArrayOf(THRESHOLD, 0f, 0f, 0f, 0f, 0f, 0f, 0f),
                longArrayOf(half.view, setup.view),
            )
            for (i in 0 until 6) {
                val level = halfSurface(half(input.width), half(input.height))
                levels[i] = level
                combined[i] = halfSurface(level.width, level.height)
                horizontal[i] =
                    halfSurface(
                        if (radius(level, i) >= 7) half(level.width) else level.width,
                        level.height,
                    )
                addFlat(
                    "bloom_downsample",
                    level,
                    floatArrayOf(1f, 0f, 0f, 0f, 0f, 0f, 0f, 0f),
                    longArrayOf(input.view, level.view),
                )
                input = level
            }
            for (i in 5 downTo 0) {
                val r = radius(levels[i]!!, i)
                val gain = 0.675f / 6 * WEIGHTS[i]
                val h = horizontal[i]!!
                val c = combined[i]!!
                addGroups(
                    "bloom_gaussian_h",
                    groups(h.width) * h.height,
                    floatArrayOf(r, -16.7f, 0f, 0f, 1f, 1f, 1f, 0f),
                    longArrayOf(levels[i]!!.view, h.view),
                )
                addGroups(
                    "bloom_fused_v",
                    groups(c.height) * c.width,
                    floatArrayOf(
                        r,
                        -16.7f,
                        (if (i < 5) 1 else 0).toFloat(),
                        0f,
                        gain,
                        gain,
                        gain,
                        0f,
                    ),
                    longArrayOf(h.view, if (i < 5) combined[i + 1]!!.view else h.view, c.view),
                )
            }
            addFlat("bloom_resize", output, ZERO, longArrayOf(combined[0]!!.view, output.view))
        }

        private fun convolution(fft: Int) {
            if (fft > maxX) throw BloomUnavailable("FFT dispatch exceeds device limits")
            val a = floatSurface(fft, fft)
            val b = floatSurface(fft, fft)
            val spectrum = floatSurface(fft, fft)
            val twiddle = floatSurface(fft, 1)
            output = floatSurface(width, height)
            val prefix = "fft_" + fft + "_"
            val angle = FogGlowKernel.degreesPerPixel(height)
            val norm = FogGlowKernel.inverseMass(angle)
            val radius = FogGlowKernel.RADIUS_PIXELS
            val taps = radius * 2 + 1
            val prefixMass = floatSurface(taps, taps)
            val rowMass = floatSurface(taps, taps)
            add(
                initial,
                "fog_glow_spatial",
                fft / 8,
                fft / 8,
                floatArrayOf(
                    angle,
                    norm,
                    (radius * radius).toFloat(),
                    radius.toFloat(),
                    0f,
                    0f,
                    0f,
                    0f,
                ),
                longArrayOf(twiddle.view, a.view, prefixMass.view),
            )
            add(
                initial,
                "fog_glow_prefix",
                tiles(taps),
                tiles(taps),
                ZERO,
                longArrayOf(prefixMass.view, rowMass.view),
            )
            add(
                initial,
                "fog_glow_prefix",
                tiles(taps),
                tiles(taps),
                floatArrayOf(java.lang.Float.intBitsToFloat(1), 0f, 0f, 0f, 0f, 0f, 0f, 0f),
                longArrayOf(rowMass.view, prefixMass.view),
            )
            add(
                initial,
                prefix + "h_forward",
                fft,
                1,
                ZERO,
                longArrayOf(a.view, twiddle.view, b.view),
            )
            add(initial, "fog_glow_transpose", fft / 8, fft / 8, ZERO, longArrayOf(b.view, a.view))
            add(
                initial,
                prefix + "h_forward",
                fft,
                1,
                ZERO,
                longArrayOf(a.view, twiddle.view, b.view),
            )
            add(
                initial,
                "fog_glow_transpose",
                fft / 8,
                fft / 8,
                ZERO,
                longArrayOf(b.view, spectrum.view),
            )
            if (Math.max(width, height) > fft - FogGlowKernel.FFT_PADDING) {
                convolutionTiled(
                    FogGlowTilePlan.over(width, height, fft, radius),
                    prefix,
                    a,
                    b,
                    twiddle,
                    spectrum,
                    prefixMass,
                )
                return
            }
            val scatterRG = floatSurface(width, height)
            val scatterRGB = floatSurface(width, height)
            for (pair in 0 until 2) {
                val first = pair == 0
                // Fog Glow preset processes the entire HDR signal without highlight boost or a
                // threshold.
                val pack =
                    if (first) floatArrayOf(0f, 0f, 0f, 0f, 1f, 0f, 0f, 1f)
                    else floatArrayOf(0f, 0f, 0f, 0f, 0f, 0f, 1f, 0f)
                add(normal, "convolution_pack", fft / 8, fft / 8, pack, longArrayOf(0, a.view))
                add(
                    normal,
                    prefix + "h_forward",
                    fft,
                    1,
                    ZERO,
                    longArrayOf(a.view, twiddle.view, b.view),
                )
                add(
                    normal,
                    prefix + "fused_v",
                    fft,
                    1,
                    ZERO,
                    longArrayOf(b.view, twiddle.view, spectrum.view, a.view),
                )
                add(
                    normal,
                    prefix + "h_inverse",
                    fft,
                    1,
                    ZERO,
                    longArrayOf(a.view, twiddle.view, b.view),
                )
                val gain = FogGlowKernel.INTENSITY
                val crop =
                    if (first) floatArrayOf(0f, 0f, 0f, 0f, gain, gain, 0f, 0f)
                    else
                        floatArrayOf(
                            0f,
                            0f,
                            java.lang.Float.intBitsToFloat(1),
                            0f,
                            0f,
                            0f,
                            gain,
                            0f,
                        )
                add(
                    normal,
                    "convolution_crop",
                    tiles(width),
                    tiles(height),
                    crop,
                    longArrayOf(
                        b.view,
                        if (first) output.view else scatterRG.view,
                        if (first) scatterRG.view else scatterRGB.view,
                    ),
                )
            }
            add(
                normal,
                "fog_glow_delta",
                tiles(width),
                tiles(height),
                floatArrayOf(
                    java.lang.Float.intBitsToFloat(radius),
                    FogGlowKernel.INTENSITY,
                    0f,
                    0f,
                    0f,
                    0f,
                    0f,
                    0f,
                ),
                longArrayOf(0, scatterRGB.view, prefixMass.view, output.view),
            )
        }

        private fun convolutionTiled(
            plan: FogGlowTilePlan,
            prefix: String,
            a: Surface,
            b: Surface,
            twiddle: Surface,
            spectrum: Surface,
            prefixMass: Surface,
        ) {
            tileCount = plan.tiles.size
            tileFft = plan.fft
            val fft = plan.fft
            val radius = plan.radius
            val start = normal.size
            for (tile in plan.tiles) {
                val firstTile = normal.size == start
                val region =
                    floatArrayOf(
                        bits(tile.x),
                        bits(tile.y),
                        bits(tile.width),
                        bits(tile.height),
                        bits(radius),
                        FogGlowKernel.INTENSITY,
                        0f,
                        0f,
                    )
                val gx = tiles(tile.width)
                val gy = tiles(tile.height)
                for (pair in 0 until 2) {
                    val first = pair == 0
                    val templateSlot = start + pair * 5
                    val pack =
                        floatArrayOf(
                            bits(tile.x),
                            bits(tile.y),
                            bits(radius),
                            0f,
                            (if (first) 1 else 0).toFloat(),
                            0f,
                            (if (first) 0 else 1).toFloat(),
                            (if (first) 1 else 0).toFloat(),
                        )
                    if (firstTile) {
                        add(
                            normal,
                            "fog_glow_tile_pack",
                            fft / 8,
                            fft / 8,
                            pack,
                            longArrayOf(0, a.view),
                        )
                        add(
                            normal,
                            prefix + "h_forward",
                            fft,
                            1,
                            ZERO,
                            longArrayOf(a.view, twiddle.view, b.view),
                        )
                        add(
                            normal,
                            prefix + "fused_v",
                            fft,
                            1,
                            ZERO,
                            longArrayOf(b.view, twiddle.view, spectrum.view, a.view),
                        )
                        add(
                            normal,
                            prefix + "h_inverse",
                            fft,
                            1,
                            ZERO,
                            longArrayOf(a.view, twiddle.view, b.view),
                        )
                        if (first) {
                            add(
                                normal,
                                "fog_glow_tile_rg",
                                gx,
                                gy,
                                region,
                                longArrayOf(b.view, output.view),
                            )
                        } else {
                            add(
                                normal,
                                "fog_glow_tile_finish",
                                gx,
                                gy,
                                region,
                                longArrayOf(b.view, 0, prefixMass.view, output.view),
                            )
                        }
                    } else {
                        val packPass = normal.get(templateSlot)
                        normal.add(
                            Pass(
                                packPass.pipeline,
                                packPass.set,
                                packPass.x,
                                packPass.y,
                                pack,
                                packPass.externalViews,
                            )
                        )
                        for (i in 1..3) {
                            normal.add(normal.get(templateSlot + i))
                        }
                        val crop = normal.get(templateSlot + 4)
                        normal.add(
                            Pass(crop.pipeline, crop.set, gx, gy, region, crop.externalViews)
                        )
                    }
                }
            }
        }

        private fun addFlat(
            name: String,
            surface: Surface,
            constants: FloatArray,
            views: LongArray,
        ) {
            addGroups(name, groups(checkedArea(surface.width, surface.height)), constants, views)
        }

        private fun addGroups(name: String, total: Int, constants: FloatArray, views: LongArray) {
            val x = Math.min(maxX, total)
            val y = 1 + (total - 1) / x
            add(normal, name, x, y, constants, views)
        }

        private fun add(
            list: MutableList<Pass>,
            name: String,
            x: Int,
            y: Int,
            constants: FloatArray,
            views: LongArray,
        ) {
            if (x < 1 || y < 1 || x > maxX || y > maxY)
                throw BloomUnavailable("dispatch exceeds device limits")
            val p = pipelines.computeIfAbsent(name, { k -> createPipeline(device, k, views.size) })
            val dynamic = Arrays.stream(views).anyMatch({ view -> view == 0L })
            list.add(
                Pass(
                    p,
                    if (dynamic) 0L else bind(device, descriptors, p, views),
                    x,
                    y,
                    constants,
                    if (dynamic) views else null,
                )
            )
        }

        fun prepare(sourceView: Long): Frame {
            val pool = createPool(device, 3, 8)
            val reuse = if (tileCount > 0) IdentityHashMap<LongArray, Long>() else null
            try {
                val dispatches = ArrayList<Dispatch>(initial.size + normal.size)
                if (!initialized) {
                    for (pass in initial) {
                        dispatches.add(Dispatch(pass, pass.set))
                    }
                }
                for (pass in normal) {
                    var set = pass.set
                    if (pass.dynamic()) {
                        val reuseKey = pass.externalViews
                        val cached = if (reuse == null) null else reuse.get(reuseKey)
                        if (cached != null) {
                            set = cached
                        } else {
                            val views = reuseKey!!.clone()
                            for (i in 0 until views.size) {
                                if (views[i] == 0L) {
                                    views[i] = sourceView
                                }
                            }
                            set = bind(device, pool, pass.pipeline, views)
                            if (reuse != null) {
                                reuse.put(reuseKey, set)
                            }
                        }
                    }
                    dispatches.add(Dispatch(pass, set))
                }
                frameCount++
                return Frame(this, pool, dispatches)
            } catch (failure: RuntimeException) {
                vkDestroyDescriptorPool(device, pool, null)
                throw failure
            }
        }

        private fun halfSurface(w: Int, h: Int): Surface =
            surface(w, h, VK_FORMAT_R16G16B16A16_SFLOAT)

        private fun floatSurface(w: Int, h: Int): Surface =
            surface(w, h, VK_FORMAT_R32G32B32A32_SFLOAT)

        private fun surface(w: Int, h: Int, format: Int): Surface {
            var image = 0L
            var memory = 0L
            var view = 0L
            try {
                MemoryStack.stackPush().use { stack ->
                    val info =
                        VkImageCreateInfo.calloc(stack)
                            .`sType$Default`()
                            .imageType(VK_IMAGE_TYPE_2D)
                            .format(format)
                            .mipLevels(1)
                            .arrayLayers(1)
                            .samples(VK_SAMPLE_COUNT_1_BIT)
                            .tiling(VK_IMAGE_TILING_OPTIMAL)
                            .usage(VK_IMAGE_USAGE_STORAGE_BIT)
                            .sharingMode(VK_SHARING_MODE_EXCLUSIVE)
                            .initialLayout(VK_IMAGE_LAYOUT_UNDEFINED)
                    info.extent().set(w, h, 1)
                    val out = stack.mallocLong(1)
                    check(vkCreateImage(device, info, null, out), "create intermediate")
                    image = out.get(0)
                    val req = VkMemoryRequirements.calloc(stack)
                    vkGetImageMemoryRequirements(device, image, req)
                    if (req.size() > LIVE_BUDGET - allocatedBytes)
                        throw BloomUnavailable("512 MiB live resource budget")
                    val props = VkPhysicalDeviceMemoryProperties.calloc(stack)
                    vkGetPhysicalDeviceMemoryProperties(device.getPhysicalDevice(), props)
                    var type = 0
                    while (
                        type < props.memoryTypeCount() &&
                            (((req.memoryTypeBits() ushr type) and 1) == 0 ||
                                (props.memoryTypes(type).propertyFlags() and
                                    VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) == 0)
                    ) {
                        type++
                    }
                    if (type == props.memoryTypeCount())
                        throw BloomUnavailable("device-local memory type missing")
                    check(
                        vkAllocateMemory(
                            device,
                            VkMemoryAllocateInfo.calloc(stack)
                                .`sType$Default`()
                                .allocationSize(req.size())
                                .memoryTypeIndex(type),
                            null,
                            out,
                        ),
                        "allocate intermediate",
                    )
                    memory = out.get(0)
                    check(vkBindImageMemory(device, image, memory, 0L), "bind intermediate")
                    val vi =
                        VkImageViewCreateInfo.calloc(stack)
                            .`sType$Default`()
                            .image(image)
                            .viewType(VK_IMAGE_VIEW_TYPE_2D)
                            .format(format)
                    vi.subresourceRange().set(VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1)
                    check(vkCreateImageView(device, vi, null, out), "create intermediate view")
                    view = out.get(0)
                    val result = Surface(w, h, image, memory, view, req.size())
                    images.add(result)
                    allocatedBytes += result.bytes
                    return result
                }
            } catch (failure: RuntimeException) {
                if (view != 0L) {
                    vkDestroyImageView(device, view, null)
                }
                if (image != 0L) {
                    vkDestroyImage(device, image, null)
                }
                if (memory != 0L) {
                    vkFreeMemory(device, memory, null)
                }
                throw failure
            }
        }

        fun disposeIfRetired() {
            if (retired && frameCount == 0) {
                dispose()
            }
        }

        private fun dispose() {
            live.remove(this)
            vkDestroyDescriptorPool(device, descriptors, null)
            for (p in pipelines.values) {
                vkDestroyPipeline(device, p.pipeline, null)
                vkDestroyPipelineLayout(device, p.layout, null)
                vkDestroyDescriptorSetLayout(device, p.descriptors, null)
            }
            for (i in images) {
                vkDestroyImageView(device, i.view, null)
                vkDestroyImage(device, i.image, null)
                vkFreeMemory(device, i.memory, null)
                allocatedBytes -= i.bytes
            }
        }

        companion object {
            private fun bits(value: Int): Float = java.lang.Float.intBitsToFloat(value)
        }
    }

    @JvmStatic
    fun fftExtent(w: Int, h: Int): Int {
        if (w < 1 || h < 1) throw BloomUnavailable("invalid render extent")
        val longest = Math.max(w, h)
        if (longest <= 1024 - FogGlowKernel.FFT_PADDING) return 1024
        return 2048
        // Larger extents use overlap-save, not a larger FFT or a downsample.
    }

    private fun radius(level: Surface, i: Int): Float =
        Math.clamp(level.width * WIDTHS[i] * 4 * 0.005f, 0.00001f, 31f)

    private fun half(n: Int): Int = 1 + (n - 1) / 2

    private fun tiles(n: Int): Int = 1 + (n - 1) / 8

    private fun groups(n: Int): Int = 1 + (n - 1) / LANES

    private fun checkedArea(w: Int, h: Int): Int {
        val area = w.toLong() * h
        if (area > Integer.MAX_VALUE)
            throw BloomUnavailable("storage image area exceeds shader index range")
        return area.toInt()
    }

    private fun createPool(device: VkDevice, sets: Int, descriptors: Int): Long {
        MemoryStack.stackPush().use { stack ->
            val sizes = VkDescriptorPoolSize.calloc(1, stack)
            sizes.get(0).type(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(descriptors)
            val out = stack.mallocLong(1)
            check(
                vkCreateDescriptorPool(
                    device,
                    VkDescriptorPoolCreateInfo.calloc(stack)
                        .`sType$Default`()
                        .maxSets(sets)
                        .pPoolSizes(sizes),
                    null,
                    out,
                ),
                "create descriptor pool",
            )
            return out.get(0)
        }
    }

    private fun bind(device: VkDevice, pool: Long, pipeline: Pipeline, views: LongArray): Long {
        MemoryStack.stackPush().use { stack ->
            val out = stack.mallocLong(1)
            check(
                vkAllocateDescriptorSets(
                    device,
                    VkDescriptorSetAllocateInfo.calloc(stack)
                        .`sType$Default`()
                        .descriptorPool(pool)
                        .pSetLayouts(stack.longs(pipeline.descriptors)),
                    out,
                ),
                "allocate descriptor set",
            )
            val set = out.get(0)
            val writes = VkWriteDescriptorSet.calloc(views.size, stack)
            val infos = VkDescriptorImageInfo.calloc(views.size, stack)
            for (i in 0 until views.size) {
                infos.get(i).imageView(views[i]).imageLayout(VK_IMAGE_LAYOUT_GENERAL)
                writes
                    .get(i)
                    .`sType$Default`()
                    .dstSet(set)
                    .dstBinding(i)
                    .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE)
                    .descriptorCount(1)
                    .pImageInfo(VkDescriptorImageInfo.create(infos.get(i).address(), 1))
            }
            vkUpdateDescriptorSets(device, writes, null)
            return set
        }
    }

    private fun createPipeline(device: VkDevice, shader: String, count: Int): Pipeline {
        var module = 0L
        var descriptors = 0L
        var layout = 0L
        val compiler = shaderc_compiler_initialize()
        var result = 0L
        if (compiler == 0L) throw BloomUnavailable("shader compiler unavailable")
        try {
            MemoryStack.stackPush().use { stack ->
                NativeBloom::class.java.getResourceAsStream("/bloom/" + shader + ".comp").use { `in`
                    ->
                    if (`in` == null) throw BloomUnavailable("shader resource missing: " + shader)
                    val source = String(`in`.readAllBytes(), StandardCharsets.UTF_8)
                    result =
                        shaderc_compile_into_spv(
                            compiler,
                            source,
                            shaderc_compute_shader,
                            shader + ".comp",
                            "main",
                            0L,
                        )
                    if (
                        result == 0L ||
                            shaderc_result_get_compilation_status(result) !=
                                shaderc_compilation_status_success
                    )
                        throw BloomUnavailable(
                            if (result == 0L) "shader compilation failed: " + shader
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
                        "create shader module",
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
                        "create descriptor layout",
                    )
                    descriptors = out.get(0)
                    val push = VkPushConstantRange.calloc(1, stack)
                    push.get(0).offset(0).size(PUSH_BYTES).stageFlags(VK_SHADER_STAGE_COMPUTE_BIT)
                    check(
                        vkCreatePipelineLayout(
                            device,
                            VkPipelineLayoutCreateInfo.calloc(stack)
                                .`sType$Default`()
                                .pSetLayouts(stack.longs(descriptors))
                                .pPushConstantRanges(push),
                            null,
                            out,
                        ),
                        "create pipeline layout",
                    )
                    layout = out.get(0)
                    val ci = VkComputePipelineCreateInfo.calloc(1, stack)
                    ci.get(0)
                        .`sType$Default`()
                        .layout(layout)
                        .basePipelineIndex(-1)
                        .stage()
                        .`sType$Default`()
                        .stage(VK_SHADER_STAGE_COMPUTE_BIT)
                        .module(module)
                        .pName(stack.UTF8("main"))
                    check(
                        vkCreateComputePipelines(device, 0L, ci, null, out),
                        "create " + shader + " pipeline",
                    )
                    return Pipeline(descriptors, layout, out.get(0), count)
                }
            }
        } catch (failure: Throwable) {
            if (failure !is IOException && failure !is RuntimeException) throw failure
            if (layout != 0L) {
                vkDestroyPipelineLayout(device, layout, null)
            }
            if (descriptors != 0L) {
                vkDestroyDescriptorSetLayout(device, descriptors, null)
            }
            if (failure is RuntimeException) throw failure
            throw BloomUnavailable("cannot read shader " + shader)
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

    private fun barrier(cmd: VkCommandBuffer, stack: MemoryStack, source: Int, access: Int) {
        val memory = VkMemoryBarrier.calloc(1, stack)
        memory
            .get(0)
            .`sType$Default`()
            .srcAccessMask(access)
            .dstAccessMask(VK_ACCESS_SHADER_READ_BIT or VK_ACCESS_SHADER_WRITE_BIT)
        vkCmdPipelineBarrier(
            cmd,
            source,
            VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
            0,
            memory,
            null,
            null,
        )
    }

    private fun check(result: Int, what: String) {
        if (result == VK_ERROR_DEVICE_LOST)
            throw IllegalStateException(what + ": Vulkan device lost")
        if (result != VK_SUCCESS) throw BloomUnavailable(what + ": VkResult " + result)
    }

    private class BloomUnavailable : RuntimeException {
        constructor(message: String?) : super(message) {}
    }
}
