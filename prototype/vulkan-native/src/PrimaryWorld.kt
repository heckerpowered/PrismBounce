package prism.primary

import com.mojang.blaze3d.systems.RenderSystem
import com.mojang.renderpearl.api.GpuFormat
import com.mojang.renderpearl.api.commands.GpuFence
import com.mojang.renderpearl.backend.vulkan.VulkanCommandEncoder
import com.mojang.renderpearl.backend.vulkan.VulkanGpuTexture
import com.mojang.renderpearl.frontend.FrontendCommandEncoder
import java.nio.file.Files
import java.nio.file.Path
import java.util.ArrayDeque
import java.util.ArrayList
import net.fabricmc.api.ClientModInitializer
import net.minecraft.client.Minecraft
import net.minecraft.client.renderer.GameRenderer
import org.joml.Matrix4f
import org.joml.Vector3f
import org.joml.Vector4f
import org.lwjgl.vulkan.VK10.vkEndCommandBuffer
import prism.nativeemission.NativeEmissionSceneBuffer

class PrimaryWorld : ClientModInitializer {
    @JvmRecord
    private data class Options(
        val scene: Path,
        val dimension: String,
        val ox: Double,
        val oy: Double,
        val oz: Double,
        val skyScale: Float,
        val samples: Int,
    ) {
        companion object {
            @Throws(java.io.IOException::class)
            @JvmStatic
            fun read(path: Path): Options {
                val properties = java.util.Properties()
                Files.newBufferedReader(path).use { reader -> properties.load(reader) }
                val dimension = properties.getProperty("dimension", "")
                if (dimension.all(Character::isWhitespace))
                    throw IllegalArgumentException("Scene dimension must be specified")
                return Options(
                    path.toAbsolutePath().getParent(),
                    dimension,
                    number(properties, "origin.x", 0.0, -Double.MAX_VALUE, Double.MAX_VALUE),
                    number(properties, "origin.y", 0.0, -Double.MAX_VALUE, Double.MAX_VALUE),
                    number(properties, "origin.z", 0.0, -Double.MAX_VALUE, Double.MAX_VALUE),
                    number(properties, "skyScale", 1.0, 0.0, 16.0).toFloat(),
                    Integer.parseInt(properties.getProperty("samples", "1")),
                )
            }

            private fun number(
                p: java.util.Properties,
                key: String,
                fallback: Double,
                minimum: Double,
                maximum: Double,
            ): Double {
                val n =
                    java.lang.Double.parseDouble(
                        p.getProperty(key, java.lang.Double.toString(fallback))
                    )
                if (!java.lang.Double.isFinite(n) || n < minimum || n > maximum)
                    throw IllegalArgumentException(key)
                return n
            }
        }
    }

    @JvmRecord
    private data class Pending(val fence: GpuFence, val disposers: ArrayList<Runnable>) {
        fun close() {
            fence.close()
            disposers.forEach(Runnable::run)
        }
    }

    @JvmRecord private data class CapturedScene(val words: IntArray, val rays: NativeRayData?)

    override fun onInitializeClient() {
        val config = System.getProperty("prism.native.scene") ?: return
        val loaded =
            try {
                Options.read(Path.of(config))
            } catch (e: java.io.IOException) {
                throw java.io.UncheckedIOException("Cannot read native scene configuration", e)
            }
        options = loaded
        if (loaded.samples !in 1..64) throw IllegalArgumentException("samples must be 1..64")
    }

    /**
     * The full client installs the RR consumer. A standalone renderer writes the display image
     * directly and has no guide image owner.
     */
    interface Reconstruction {
        fun asyncRequested(): Boolean

        fun frameGeneration(): Boolean

        fun resetHistory()

        fun clearGuides()

        fun publish(trace: PrimaryCompute, frame: Int, reset: Boolean)

        fun closeDraw()
    }

    companion object {
        private var options: Options? = null
        private var program: PrimaryCompute? = null
        private var alternate: PrimaryCompute? = null
        private var lastView: PrimaryCompute? = null
        private val photos: VcmScreenshots = VcmScreenshots()
        private var async: AsyncRrTimeline? = null
        private var lastRequested: Boolean = false
        private var displayedThisFrame: Boolean = false
        private var observedNativeRr: Boolean = false
        private var asyncBlocked: String? = null

        @JvmStatic
        fun asyncStatus(): String {
            if (async != null) return "on (next-frame PT on independent compute)"
            if (!asyncRequested()) return "off"
            if (asyncBlocked != null) return "synchronous (" + asyncBlocked + ")"
            return "synchronous (waiting for native RR)"
        }

        private var captured: CapturedScene? = null
        private var acceleration: HardwareScene? = null
        private var rayFallback: Boolean = false
        private var device: org.lwjgl.vulkan.VkDevice? = null
        private var reconstruction: Reconstruction? = null
        private val pending: ArrayDeque<Pending> = ArrayDeque<PrimaryWorld.Pending>()
        private var disposers: ArrayList<Runnable> = ArrayList<Runnable>()
        private var world: Any? = null
        private var width: Int = 0
        private var height: Int = 0
        private var frame: Int = 0
        private var prevForward: Vector3f? = null
        private var prevX: Float = 0f
        private var prevY: Float = 0f
        private var prevZ: Float = 0f
        private var prevFov: Float = 0f

        @JvmStatic
        fun installReconstruction(consumer: Reconstruction) {
            reconstruction = consumer
        }

        @JvmStatic
        fun displayed(retire: Runnable) {
            disposers.add(retire)
            displayedThisFrame = true
            observedNativeRr = true
        }

        private fun asyncRequested(): Boolean = reconstruction?.asyncRequested() == true

        @JvmStatic
        fun replaceWorld(): Boolean {
            val mc = Minecraft.getInstance()
            val config = options ?: return false
            val level = mc.level ?: return false
            return mc.player != null &&
                config.dimension == level.dimension().identifier().toString()
        }

        private fun encoder(): VulkanCommandEncoder {
            val enc = RenderSystem.getDevice().createCommandEncoder()
            val backend = if (enc is FrontendCommandEncoder) enc.backend() else enc
            if (backend !is VulkanCommandEncoder)
                throw IllegalStateException("Native PrismBounce requires Vulkan")
            return backend
        }

        @Throws(java.io.IOException::class)
        private fun snapshot(mc: Minecraft): CapturedScene {
            val id =
                net.minecraft.resources.Identifier.withDefaultNamespace(
                    "textures/environment/clouds.png"
                )
            var cloudWords: IntArray
            mc.getResourceManager().getResourceOrThrow(id).open().use { `in` ->
                com.mojang.blaze3d.platform.NativeImage.read(`in`).use { cloud ->
                    val w = cloud.getWidth()
                    val h = cloud.getHeight()
                    cloudWords = IntArray(2 + Math.multiplyExact(w, h))
                    cloudWords[0] = w
                    cloudWords[1] = h
                    for (z in 0 until h) {
                        for (x in 0 until w) {
                            cloudWords[2 + z * w + x] = (cloud.getPixel(x, z) ushr 24)
                        }
                    }
                }
            }
            val config = options!!
            val scene = config.scene
            val mesh = Files.readAllBytes(scene.resolve("geometry.pbm"))
            val materials = Files.readAllBytes(scene.resolve("materials.mtl"))
            var rays: NativeRayData? = null
            try {
                rays = NativeRayData.read(scene, mesh, materials)
            } catch (invalid: Throwable) {
                if (invalid !is java.io.IOException && invalid !is IllegalArgumentException)
                    throw invalid
                if (NativeRayData.mode() == NativeRayData.Mode.RequireHardware) throw invalid
                System.out.printf("PRISM_NATIVE_RAYS_METADATA_FALLBACK %s%n", invalid.message)
            }
            if (rays != null) {
                cloudWords = rays.addContacts(cloudWords)
            }
            FogGlassPlanes.applyOpticalSidecar(scene, materials)
            val packed =
                NativeEmissionSceneBuffer.pack(
                        mesh,
                        materials,
                        Files.readAllBytes(scene.resolve("emission.pbe")),
                        cloudWords,
                    )
                    .words()
            var output = IntArray(packed.remaining())
            packed.get(output)
            val glass = output.size
            output = FogGlassPlanes.append(output)
            val lights = output.size
            output = LightTree.append(output)
            val ranks = output.size
            output = SamplePattern.appendRanks(output)
            var far = 0
            val fields = System.getProperty("prism.native.farField")
            if (fields != null) {
                if (!mc.level!!.dimension().equals(net.minecraft.world.level.Level.OVERWORLD))
                    throw IllegalArgumentException("Far terrain requires the Overworld")
                val server = mc.getSingleplayerServer()
                val seed =
                    if (server == null) java.lang.Long.getLong("prism.far.serverSeed")
                    else java.lang.Long.valueOf(server.overworld().getSeed())
                far = output.size
                output = TerrainField.append(output, fields, seed, config.ox, config.oy, config.oz)
            }
            val transport = output.size
            output = TransportTables.append(output, scene, config.oy, far)
            val end = output.size + 1
            output = java.util.Arrays.copyOf(output, Math.addExact(end, 4))
            output[end - 1] = transport
            output[end] = glass
            output[end + 1] = lights
            output[end + 2] = ranks
            output[end + 3] = far
            return CapturedScene(output, rays)
        }

        @Throws(Exception::class)
        private fun createRenderer(w: Int, h: Int): PrimaryCompute {
            val mode = NativeRayData.mode()
            val requested = RayVariants.requested()
            System.out.printf(
                "PRISM_NATIVE_REQUESTED backend=%s dispatch=%s clustered=%b partitioned=%b swizzleWidth=%d asyncRr=%b%n",
                mode,
                PathDispatch.selected(),
                requested.clustered,
                requested.partitioned,
                WorkgroupSwizzle.requestedWidth(),
                asyncRequested(),
            )
            val scene = captured!!
            val rays = scene.rays
            if (mode != NativeRayData.Mode.Software && !rayFallback) {
                val unavailable =
                    when {
                        rays == null -> "scene has no verified section/contact sidecars"
                        !HardwareScene.available(device!!) -> "logical device has no KHR ray query"
                        else ->
                            try {
                                return createHardwareRenderer(w, h, scene.words, rays)
                            } catch (failure: Exception) {
                                if (
                                    mode == NativeRayData.Mode.RequireHardware ||
                                        deviceLost(failure)
                                )
                                    throw failure
                                closeAcceleration()
                                failure.message
                            }
                    }
                if (mode == NativeRayData.Mode.RequireHardware)
                    throw IllegalStateException(unavailable)
                System.out.printf("PRISM_NATIVE_RAYS backend=software fallback=%s%n", unavailable)
                rayFallback = true
            }
            if (requested.usesAlternateAcceleration()) {
                System.out.println(
                    "PRISM_AS_FALLBACK reason=software backend cannot use CLAS or PTLAS"
                )
            }
            val dispatch = PathDispatch.resolved(false, false, RayVariants.STANDARD)
            val renderer =
                PrimaryCompute(
                    device!!,
                    w,
                    h,
                    scene.words,
                    null,
                    rays != null,
                    dispatch,
                    reconstruction != null,
                )
            System.out.printf(
                "PRISM_NATIVE_EFFECTIVE backend=software dispatch=%s clustered=false partitioned=false swizzleWidth=%d%n",
                dispatch,
                dispatch.swizzleWidth(false),
            )
            return renderer
        }

        // Retry a rejected accelerated pipeline once with plain KHR before allowing software.
        @Throws(Exception::class)
        private fun createHardwareRenderer(
            w: Int,
            h: Int,
            words: IntArray,
            rays: NativeRayData,
        ): PrimaryCompute {
            val geometry =
                acceleration ?: buildHardwareScene(words, rays).also { acceleration = it }
            try {
                return createHardwareProgram(w, h, words, geometry)
            } catch (e: Exception) {
                if (deviceLost(e)) throw e
                when {
                    geometry.hasMicromap() ->
                        System.out.printf("PRISM_OMM_DISABLED reason=pipeline: %s%n", e.message)
                    geometry.clustered() || geometry.partitioned() ->
                        System.out.printf(
                            "PRISM_AS_FALLBACK backend=standard-khr reason=accelerated pipeline validation failed: %s%n",
                            e.message,
                        )
                    else -> throw e
                }
            }
            closeAcceleration()
            val standard =
                HardwareScene(device!!, words, rays.withoutOpacity(), RayVariants.STANDARD)
            acceleration = standard
            return createHardwareProgram(w, h, words, standard)
        }

        @Throws(Exception::class)
        private fun createHardwareProgram(
            w: Int,
            h: Int,
            words: IntArray,
            geometry: HardwareScene,
        ): PrimaryCompute {
            val logicalDevice = device!!
            val caps = logicalDevice.getCapabilities()
            val active = RayVariants(geometry.clustered(), geometry.partitioned())
            var dispatch =
                PathDispatch.resolved(
                    true,
                    caps.VK_KHR_ray_tracing_pipeline &&
                        caps.VK_EXT_ray_tracing_invocation_reorder &&
                        caps.vkCmdTraceRaysKHR != 0L,
                    active,
                )
            fun create() =
                PrimaryCompute(
                    logicalDevice,
                    w,
                    h,
                    words,
                    geometry,
                    true,
                    dispatch,
                    reconstruction != null,
                )
            val renderer =
                try {
                    create()
                } catch (e: Exception) {
                    if (!dispatch.isRayGen() || deviceLost(e)) throw e
                    System.out.printf("PRISM_SER_FALLBACK dispatch=compute reason=%s%n", e.message)
                    dispatch = PathDispatch.Compute
                    create()
                }
            val swizzle = dispatch.swizzleWidth(true)
            if (WorkgroupSwizzle.requestedWidth() != 0 && swizzle == 0) {
                System.out.println(
                    "PRISM_SWIZZLE_FALLBACK reason=workgroup remapping requires hardware Compute"
                )
            }
            System.out.printf(
                "PRISM_NATIVE_RAYS backend=hardware dispatch=%s clustered=%b partitioned=%b swizzleWidth=%d%n",
                dispatch,
                active.clustered,
                active.partitioned,
                swizzle,
            )
            return renderer
        }

        private fun buildHardwareScene(words: IntArray, rays: NativeRayData): HardwareScene {
            val requested = RayVariants.requested()
            val caps = device!!.getCapabilities()
            val active =
                requested.supportedBy(
                    caps.VK_NV_cluster_acceleration_structure &&
                        caps.vkGetClusterAccelerationStructureBuildSizesNV != 0L &&
                        caps.vkCmdBuildClusterAccelerationStructureIndirectNV != 0L,
                    caps.VK_NV_partitioned_acceleration_structure &&
                        caps.vkGetPartitionedAccelerationStructuresBuildSizesNV != 0L &&
                        caps.vkCmdBuildPartitionedAccelerationStructuresNV != 0L,
                )
            if (requested.clustered && !active.clustered) {
                System.out.println(
                    "PRISM_CLAS_FALLBACK reason=logical-device feature or commands unavailable"
                )
            }
            if (requested.partitioned && !active.partitioned) {
                System.out.println(
                    "PRISM_PTLAS_FALLBACK reason=logical-device feature or commands unavailable"
                )
            }
            try {
                return HardwareScene(device!!, words, rays, active)
            } catch (e: RuntimeException) {
                if (deviceLost(e)) throw e
                if (rays.opacity() != null) {
                    System.out.printf("PRISM_OMM_DISABLED reason=build: %s%n", e.message)
                } else if (active.usesAlternateAcceleration()) {
                    System.out.printf(
                        "PRISM_AS_FALLBACK backend=standard-khr reason=%s%n",
                        e.message,
                    )
                } else {
                    throw e
                }
                return HardwareScene(device!!, words, rays.withoutOpacity(), RayVariants.STANDARD)
            }
        }

        private fun deviceLost(reason: Exception): Boolean =
            reason is PrimaryCompute.VulkanFailure &&
                reason.result == org.lwjgl.vulkan.VK10.VK_ERROR_DEVICE_LOST

        @Throws(Exception::class)
        private fun activateAsync(
            vkDevice: com.mojang.renderpearl.backend.vulkan.VulkanDevice,
            w: Int,
            h: Int,
        ): Boolean {
            var reason: String? =
                if (
                    NativeRayData.mode() == NativeRayData.Mode.Software ||
                        rayFallback ||
                        captured!!.rays == null ||
                        !HardwareScene.available(device!!)
                )
                    "native Vulkan hardware ray queries unavailable"
                else AsyncRrTimeline.unavailable(vkDevice)
            val requestedConflict = asyncAccelerationConflict()
            if (requestedConflict != null) {
                reason = requestedConflict
            } else if (
                System.getProperty("prism.java.scene.mode") != null ||
                    java.lang.Boolean.getBoolean("prism.sharc") ||
                    java.lang.Boolean.getBoolean("prism.rt.dynamic")
            ) {
                reason = "experimental scene/cache/backend not admitted"
            }
            if (reconstruction!!.frameGeneration()) {
                reason = "disable DLSS Frame Generation before enabling async RR"
            }
            if (reason != null) {
                blockAsync(reason)
                return false
            }
            releaseDraw()
            // HardwareScene allocations are exclusive to the producing queue. Never reuse the
            // old graphics allocation from compute (or vice versa) across a mode switch.
            closeAcceleration()
            try {
                // Publish each owner immediately so releaseDraw can unwind a partial setup.
                val timeline = AsyncRrTimeline(vkDevice)
                async = timeline
                val logicalDevice = device!!
                val scene = captured!!
                acceleration =
                    HardwareScene(logicalDevice, scene.words, scene.rays!!, RayVariants.STANDARD)
                val families = timeline.imageFamilies()
                fun createSlot() =
                    PrimaryCompute(
                        logicalDevice,
                        w,
                        h,
                        scene.words,
                        acceleration,
                        true,
                        PathDispatch.Compute,
                        families,
                    )
                program = createSlot()
                alternate = createSlot()
                reconstruction!!.resetHistory()
                System.out.println("PRISM_ASYNC_RR effective=on nextFrameOverlap=true buffers=2")
                return true
            } catch (failure: Exception) {
                if (
                    failure is PrimaryCompute.VulkanFailure &&
                        failure.result == org.lwjgl.vulkan.VK10.VK_ERROR_DEVICE_LOST
                )
                    throw failure
                releaseDraw()
                closeAcceleration()
                blockAsync(
                    if (failure.message == null) failure.javaClass.simpleName else failure.message
                )
                return false
            }
        }

        private fun asyncAccelerationConflict(): String? {
            if (RayVariants.compact())
                return "BLAS compaction uses graphics-queue completion fences"
            return AsyncRrPlan.accelerationConflict(
                RayVariants.requested(),
                PathDispatch.selected(),
            )
        }

        private fun blockAsync(reason: String?) {
            asyncBlocked = reason
            System.out.printf("PRISM_ASYNC_RR effective=off reason=%s%n", reason)
        }

        @JvmStatic
        fun requestPhoto(client: Minecraft): Boolean {
            if (
                lastView == null ||
                    !TransportSettings.F2_VCM ||
                    !replaceWorld() ||
                    world !== client.level
            )
                return false
            photos.request(
                lastView,
                client.gameDirectory,
                client.gameRenderer.mainRenderTarget(),
                { message -> client.execute({ client.showDebugChat(message) }) },
            )
            return true
        }

        @JvmStatic
        fun render(renderer: GameRenderer) {
            reconstruction?.clearGuides()
            val mc = Minecraft.getInstance()
            try {
                val target = renderer.mainRenderTarget()
                if (target.getColorTexture()!!.getFormat() != GpuFormat.RGBA8_UNORM)
                    throw IllegalStateException("Native PrismBounce requires a Vulkan RGBA8 target")
                val texture =
                    target.getColorTexture() as? VulkanGpuTexture
                        ?: throw IllegalStateException(
                            "Native PrismBounce requires a Vulkan RGBA8 target"
                        )
                if (world != null && world !== mc.level) {
                    release()
                }
                if (program != null && (width != target.width || height != target.height)) {
                    val wasAsync = async != null
                    releaseDraw()
                    if (wasAsync) {
                        closeAcceleration()
                    }
                }
                val vk = encoder()
                val vkDevice = (vk as prism.primary.mixin.EncoderDevice).prismPrefixDevice()
                if (captured != null && device !== vkDevice.vkDevice()) {
                    release()
                }
                if (captured == null) {
                    device = vkDevice.vkDevice()
                    captured = snapshot(mc)
                    world = mc.level
                }
                // Change queue ownership only after the old renderer has drained.
                val requested = asyncRequested()
                if (requested != lastRequested) {
                    lastRequested = requested
                    asyncBlocked = null
                }
                if (
                    async != null &&
                        (!requested || !displayedThisFrame || reconstruction!!.frameGeneration())
                ) {
                    if (requested) {
                        blockAsync(
                            if (reconstruction!!.frameGeneration())
                                "DLSS Frame Generation was enabled"
                            else "native RR did not publish the previous frame"
                        )
                    } else {
                        System.out.println("PRISM_ASYNC_RR effective=off reason=requested")
                    }
                    releaseDraw()
                    closeAcceleration()
                    reconstruction!!.resetHistory()
                }
                if (requested && asyncBlocked == null) {
                    val conflict = asyncAccelerationConflict()
                    if (conflict != null) {
                        blockAsync(conflict)
                    }
                }
                // Wait for a native RR frame and finish any F2 capture before switching queues.
                val changeToAsync =
                    async == null &&
                        requested &&
                        observedNativeRr &&
                        asyncBlocked == null &&
                        !photos.pending()
                if (changeToAsync) {
                    activateAsync(vkDevice, target.width, target.height)
                }
                if (program == null) {
                    program = createRenderer(target.width, target.height)
                    frame = 0
                }
                width = target.width
                height = target.height
                displayedThisFrame = false
                val cam = renderer.mainCamera()
                val levelState = renderer.gameRenderState().levelRenderState
                val state = levelState.cameraRenderState
                val config = options!!
                val celestial =
                    CelestialLighting.capture(
                        levelState,
                        cam,
                        mc.level!!.dimensionType(),
                        config.skyScale,
                    )
                val forward = Vector3f(cam.forwardVector())
                val right = Vector3f(cam.leftVector()).negate()
                val up = Vector3f(cam.upVector())
                val inverse = Matrix4f(state.projectionMatrix).invert()
                val d0 = inverse.transform(Vector4f(0f, 0f, 0f, 1f))
                val d1 = inverse.transform(Vector4f(0f, 0f, 1f, 1f))
                val z0 = Math.abs(d0.z / d0.w)
                val z1 = Math.abs(d1.z / d1.w)
                val near = Math.min(z0, z1)
                val far = Math.max(z0, z1)
                if (!(near > 0 && far > near && java.lang.Float.isFinite(far)))
                    throw IllegalStateException("Invalid projection near/far")
                val x = (state.pos.x - config.ox).toFloat()
                val y = (state.pos.y - config.oy).toFloat()
                val z = (state.pos.z - config.oz).toFloat()
                val fov = 1f / Math.abs(state.projectionMatrix.m11())
                val reset = prevForward == null
                if (reset) {
                    prevForward = forward
                    prevX = x
                    prevY = y
                    prevZ = z
                    prevFov = fov
                }
                val cloudBase =
                    cam.attributeProbe()
                        .getValue(
                            net.minecraft.world.attribute.EnvironmentAttributes.CLOUD_HEIGHT,
                            0f,
                        ) - (config.oy).toFloat()
                photos.prepare(program, captured!!.words)
                val cmd = vk.allocateAndBeginTransientCommandBuffer()
                ++frame
                var trace: PrimaryCompute = program!!
                val historyReset: Boolean
                val timeline = async
                if (timeline == null) {
                    historyReset =
                        trace.record(
                            cmd,
                            texture.vkImage(),
                            x,
                            y,
                            z,
                            fov,
                            forward,
                            right,
                            up,
                            prevX,
                            prevY,
                            prevZ,
                            prevFov,
                            prevForward,
                            -1,
                            near,
                            far,
                            cloudBase,
                            0f,
                            frame,
                            config.samples,
                            config.skyScale,
                            celestial,
                        )
                    photos.trace(cmd)
                } else {
                    val sequence = timeline.nextFrame()
                    if (AsyncRrPlan.slot(sequence) == 1) {
                        trace = alternate!!
                    }
                    val prefix = timeline.begin()
                    historyReset =
                        trace.recordTrace(
                            prefix,
                            x,
                            y,
                            z,
                            fov,
                            forward,
                            right,
                            up,
                            prevX,
                            prevY,
                            prevZ,
                            prevFov,
                            prevForward,
                            -1,
                            near,
                            far,
                            cloudBase,
                            0f,
                            frame,
                            config.samples,
                            config.skyScale,
                            celestial,
                        )
                    photos.trace(prefix)
                    timeline.enqueue(vk, prefix, sequence)
                    trace.copyToMain(cmd, texture.vkImage())
                }
                photos.copy(cmd)
                prevForward = forward
                prevX = x
                prevY = y
                prevZ = z
                prevFov = fov
                PrimaryCompute.check(
                    vkEndCommandBuffer(cmd),
                    "end native path trace command buffer",
                )
                vk.execute(cmd)

                // The graphics encoder now owns the commands. Frame-end fences retire their
                // resources.
                lastView = trace
                photos.publish(disposers)
                acceleration?.afterSubmission(disposers)
                reconstruction?.publish(trace, frame, reset || historyReset)
            } catch (e: Exception) {
                throw IllegalStateException("Native PrismBounce render failed", e)
            }
        }

        @JvmStatic
        fun frameEnd() {
            if (captured == null) return
            if (!replaceWorld()) {
                release()
                return
            }
            if (program == null) return
            async?.retire(encoder())
            if (!disposers.isEmpty()) {
                pending.addLast(Pending(encoder().createFence(), disposers))
                disposers = ArrayList<Runnable>()
            }
            while (pending.isNotEmpty() && pending.peekFirst().fence.awaitCompletion(0L)) {
                pending.removeFirst().close()
            }
        }

        private fun releaseDraw() {
            val timeline = async
            if (program == null && timeline == null) return
            if (timeline != null) {
                val vk = encoder()
                if (timeline.retire(vk)) {
                    vk.submit()
                }
            }
            PrimaryCompute.check(
                org.lwjgl.vulkan.VK10.vkDeviceWaitIdle(device!!),
                "wait for native renderer",
            )
            while (pending.isNotEmpty()) {
                pending.removeFirst().close()
            }
            disposers.forEach(Runnable::run)
            disposers.clear()
            photos.cancel()
            lastView = null
            reconstruction?.closeDraw()
            alternate?.close()
            alternate = null
            program?.close()
            program = null
            async?.close()
            async = null
            prevForward = null
        }

        private fun closeAcceleration() {
            acceleration?.close()
            acceleration = null
        }

        @JvmStatic
        fun release() {
            if (captured == null) return
            releaseDraw()
            closeAcceleration()
            asyncBlocked = null
            displayedThisFrame = false
            observedNativeRr = false
            captured = null
            world = null
            device = null
            rayFallback = false
        }
    }
}
