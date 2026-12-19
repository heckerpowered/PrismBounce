package prism.primary

import com.mojang.blaze3d.systems.RenderSystem
import com.mojang.renderpearl.api.GpuFormat
import com.mojang.renderpearl.api.commands.GpuFence
import com.mojang.renderpearl.backend.vulkan.VulkanCommandEncoder
import com.mojang.renderpearl.backend.vulkan.VulkanGpuTexture
import com.mojang.renderpearl.frontend.FrontendCommandEncoder
import java.util.ArrayList
import java.util.TreeMap
import java.util.concurrent.atomic.AtomicInteger
import me.snowmii.dlss.api.*
import me.snowmii.dlss.render.SceneResources
import net.fabricmc.api.ClientModInitializer
import net.minecraft.client.Minecraft
import net.minecraft.client.Screenshot
import net.minecraft.client.renderer.GameRenderer
import net.minecraft.core.BlockPos
import net.minecraft.core.registries.BuiltInRegistries
import org.joml.Matrix4f
import org.joml.Vector3f
import org.joml.Vector4f
import org.lwjgl.vulkan.VK10.vkEndCommandBuffer

class PrimaryWorld : ClientModInitializer {
    override fun onInitializeClient() {
        RayReconstruction.guides = { currentGuides }
    }

    companion object {
        private val ENABLED: Boolean = java.lang.Boolean.getBoolean("prism.primary.only")
        private val OX: Int = -24
        private val OY: Int = -64
        private val OZ: Int = -24
        private const val X: Int = 48
        private const val Y: Int = 24
        private const val Z: Int = 48
        private val saved: AtomicInteger = AtomicInteger()
        private var worldsSkipped: Int = 0
        private var handSkipped: Int = 0
        private var rendered: Int = 0
        private var fence: GpuFence? = null
        private var program: PrimaryCompute? = null
        private var complete: Boolean = false
        private var initialYaw: Float = 0f
        private var lastX: Float = 0f
        private var lastY: Float = 0f
        private var lastZ: Float = 0f
        private var lastFov: Float = 0f
        private var lastForward: Vector3f? = null
        private var currentGuides: RayReconstructionGuides? = null
        private val descriptors: ArrayList<Runnable> = ArrayList<Runnable>()
        private var cloudBase: Float = 0f
        private var drift: Float = 0f
        private var rrDisplayed: Int = 0
        private var rrLastFrame: Int = -1
        private val CONVENTIONAL: Boolean = java.lang.Boolean.getBoolean("prism.denoise.compute")
        private val MOVING: Boolean = java.lang.Boolean.getBoolean("prism.denoise.moving")
        private var strictSceneReplacements: Int = 0
        private val RESET: Boolean = java.lang.Boolean.getBoolean("prism.cloud.reset")
        private val CAPTURES: IntArray = intArrayOf(23, 24, 25, 26, 27, 28, 34, 42)

        @JvmStatic fun hasGuides(): Boolean = currentGuides != null

        @JvmStatic
        fun strictScene(): SceneResources {
            strictSceneReplacements++
            return SceneResources(currentGuides!!.noisyColor, currentGuides!!.depth!!)
        }

        @JvmStatic
        fun replaceWorld(): Boolean =
            ENABLED &&
                Minecraft.getInstance().level != null &&
                Minecraft.getInstance().player != null

        @JvmStatic
        fun skippedWorld() {
            worldsSkipped++
        }

        @JvmStatic
        fun skippedHand() {
            handSkipped++
        }

        private fun snapshot(mc: Minecraft): IntArray {
            val scene = IntArray(X * Y * Z)
            val pos = BlockPos.MutableBlockPos()
            val counts = TreeMap<String, Int>()
            for (z in 0 until Z) {
                for (y in 0 until Y) {
                    for (x in 0 until X) {
                        pos.set(x + OX, y + OY, z + OZ)
                        val block = mc.level!!.getBlockState(pos)
                        if (block.isAir() || !block.isSolidRender()) continue
                        val color = block.getMapColor(mc.level!!, pos).col
                        val light = block.getLightEmission()
                        scene[x + X * (y + Y * z)] = (color or ((light + 1) shl 24))
                        counts.merge(
                            BuiltInRegistries.BLOCK.getKey(block.getBlock()).toString(),
                            1,
                            java.lang.Integer::sum,
                        )
                    }
                }
            }
            System.out.println("PRISM_PRIMARY_LIVE_BLOCKS " + counts)
            if (counts.size < 3) throw IllegalStateException("Fixture terrain not ready: " + counts)
            val id =
                net.minecraft.resources.Identifier.withDefaultNamespace(
                    "textures/environment/clouds.png"
                )
            try {
                mc.getResourceManager().getResourceOrThrow(id).open().use { `in` ->
                    com.mojang.blaze3d.platform.NativeImage.read(`in`).use { cloud ->
                        val w = cloud.getWidth()
                        val h = cloud.getHeight()
                        val data = java.util.Arrays.copyOf(scene, scene.size + 2 + w * h)
                        data[scene.size] = w
                        data[scene.size + 1] = h
                        var cells = 0
                        for (z in 0 until h) {
                            for (x in 0 until w) {
                                val alpha = cloud.getPixel(x, z) ushr 24
                                data[scene.size + 2 + z * w + x] = alpha
                                if (alpha >= 10) {
                                    cells++
                                }
                            }
                        }
                        drift = 436.68f
                        System.out.printf(
                            "PRISM_VANILLA_CLOUD asset=%s %dx%d occupied=%d cloudBase=%f drift=%f%n",
                            id,
                            w,
                            h,
                            cells,
                            cloudBase + OY,
                            drift,
                        )
                        return data
                    }
                }
            } catch (e: java.io.IOException) {
                throw java.io.UncheckedIOException(e)
            }
        }

        @JvmStatic
        fun render(renderer: GameRenderer) {
            if (!replaceWorld() || complete || rendered >= 50) {
                currentGuides = null
                return
            }
            if (worldsSkipped < 90) {
                currentGuides = null
                return
            }
            val mc = Minecraft.getInstance()
            try {
                val enc = RenderSystem.getDevice().createCommandEncoder()
                val backend = if (enc is FrontendCommandEncoder) enc.backend() else enc
                if (backend !is VulkanCommandEncoder) throw IllegalStateException("Not Vulkan")
                val target = renderer.mainRenderTarget()
                if (target.getColorTexture()!!.getFormat() != GpuFormat.RGBA8_UNORM)
                    throw IllegalStateException(
                        "Unexpected scene target format " + target.getColorTexture()!!.getFormat()
                    )
                val texture =
                    target.getColorTexture() as? VulkanGpuTexture
                        ?: throw IllegalStateException(
                            "Unexpected scene target format " +
                                target.getColorTexture()!!.getFormat()
                        )
                val cmd = backend.allocateAndBeginTransientCommandBuffer()
                if (program == null) {
                    cloudBase =
                        renderer
                            .mainCamera()
                            .attributeProbe()
                            .getValue(
                                net.minecraft.world.attribute.EnvironmentAttributes.CLOUD_HEIGHT,
                                0f,
                            ) - OY
                    program =
                        PrimaryCompute(cmd.getDevice(), target.width, target.height, snapshot(mc))
                    initialYaw = mc.player!!.getYRot()
                    System.out.printf(
                        "PRISM_PRIMARY_READY target=%dx%d eye=%s fov=%f%n",
                        target.width,
                        target.height,
                        renderer.mainCamera().position(),
                        renderer.mainCamera().getFov(),
                    )
                }
                val cam = renderer.mainCamera()
                val state = renderer.gameRenderState().levelRenderState.cameraRenderState
                val eye = state.pos
                val forward = Vector3f(cam.forwardVector()).normalize()
                val right = forward.cross(0f, 1f, 0f, Vector3f()).normalize()
                val up = right.cross(forward, Vector3f()).normalize()
                val projection = state.projectionMatrix
                val inverse = Matrix4f(projection).invert()
                val d0 = inverse.transform(Vector4f(0f, 0f, 0f, 1f))
                val d1 = inverse.transform(Vector4f(0f, 0f, 1f, 1f))
                val z0 = Math.abs(d0.z / d0.w)
                val z1 = Math.abs(d1.z / d1.w)
                val near = Math.min(z0, z1)
                val far = Math.max(z0, z1)
                if (!(near > 0 && far > near && java.lang.Float.isFinite(far)))
                    throw IllegalStateException("bad clip range " + near + ".." + far)
                var x = (eye.x - OX).toFloat()
                var y = (eye.y - OY).toFloat()
                var z = (eye.z - OZ).toFloat()
                val fov = 0.7954358f
                x = 24.5f + (if (MOVING) rendered * 0.04f else 0f)
                y = 10.92f
                z = 33.5f
                if (lastForward == null) {
                    lastForward = forward
                    lastX = x
                    lastY = y
                    lastZ = z
                    lastFov = fov
                }
                val capture = java.util.Arrays.binarySearch(CAPTURES, rendered + 1)
                val weatherDrift = drift + (if (rendered >= 24) 287.32f else 0f)
                val trace = program!!
                if (capture >= 0) {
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
                        lastX,
                        lastY,
                        lastZ,
                        lastFov,
                        lastForward,
                        8 + capture,
                        near,
                        far,
                        cloudBase,
                        weatherDrift,
                        1000 + rendered,
                        192,
                    )
                    System.out.printf(
                        "PRISM_HISTORY frame=%d cam=%.5f,%.5f,%.5f fov=%.7f forward=%s offset=%.2f reset=%s%n",
                        rendered + 1,
                        x,
                        y,
                        z,
                        fov,
                        forward,
                        weatherDrift,
                        RESET,
                    )
                }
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
                    lastX,
                    lastY,
                    lastZ,
                    lastFov,
                    lastForward,
                    if (capture >= 0) capture else -1,
                    near,
                    far,
                    cloudBase,
                    weatherDrift,
                    rendered + 1,
                    8,
                )
                lastForward = forward
                lastX = x
                lastY = y
                lastZ = z
                lastFov = fov
                PrimaryCompute.check(vkEndCommandBuffer(cmd), "end path trace command buffer")
                backend.execute(cmd)
                ++rendered
                val frame = rendered
                if (frame == 1) {
                    System.out.printf(
                        "PRISM_STRICT_CAP near=%f far=%f input=%dx%d depth=%x%n",
                        near,
                        far,
                        target.width,
                        target.height,
                        trace.binding(4).image(),
                    )
                }
                if (CONVENTIONAL) {
                    currentGuides = null
                    RayReconstruction.enabled = false
                    rrLastFrame = frame
                    ++rrDisplayed
                    return
                }
                currentGuides =
                    RayReconstructionGuides(
                        trace.binding(0),
                        trace.binding(1),
                        trace.binding(2),
                        trace.binding(3),
                        { buffer, src, dst, w, h ->
                            if (frame == rrLastFrame)
                                throw IllegalStateException("Duplicated native display")
                            rrLastFrame = frame
                            descriptors.add(RrDisplay.record(buffer, src, dst, w, h))
                            ++rrDisplayed
                        },
                        ImageBinding(0L, 0L, 0),
                        frame == 1 || (RESET && frame == 25),
                        trace.binding(4),
                        null,
                        null,
                    )
                RayReconstruction.enabled = true
            } catch (e: Exception) {
                throw RuntimeException(e)
            }
        }

        @JvmStatic
        fun frameEnd() {
            if (!replaceWorld() || complete) return
            val mc = Minecraft.getInstance()
            if (rendered == 50 && fence == null) {
                val enc = RenderSystem.getDevice().createCommandEncoder()
                val backend = if (enc is FrontendCommandEncoder) enc.backend() else enc
                fence = (backend as VulkanCommandEncoder).createFence()
            }
            if (
                (java.util.Arrays.binarySearch(CAPTURES, rendered) >= 0) && rrLastFrame == rendered
            ) {
                Screenshot.grab(
                    mc.gameDirectory,
                    "prism-strict-rr-" + rendered + ".png",
                    mc.gameRenderer.mainRenderTarget(),
                    1,
                    { msg ->
                        System.out.println("PRISM_PRIMARY_CAPTURE " + msg.getString())
                        saved.incrementAndGet()
                    },
                )
            }
            if (fence != null && fence!!.awaitCompletion(0L) && rrDisplayed != 50) {
                throw IllegalStateException(
                    "Native RR did not display every strict PT frame: " +
                        rrDisplayed +
                        " of " +
                        rendered +
                        " / bindings " +
                        strictSceneReplacements
                )
            }
            if (fence != null && fence!!.awaitCompletion(0L) && saved.get() >= 8) {
                complete = true
                fence!!.close()
                fence = null
                if (
                    rrDisplayed != rendered ||
                        strictSceneReplacements != (if (CONVENTIONAL) 0 else rendered)
                )
                    throw IllegalStateException(
                        "RR displayed=" +
                            rrDisplayed +
                            " strict=" +
                            strictSceneReplacements +
                            " traced=" +
                            rendered
                    )
                for (d in descriptors) {
                    d.run()
                }
                RrDisplay.close()
                try {
                    program!!.exportGuides(mc.gameDirectory.toPath().resolve("history-guides.bin"))
                } catch (e: java.io.IOException) {
                    throw java.io.UncheckedIOException(e)
                }
                program!!.close()
                program = null
                currentGuides = null
                RayReconstruction.enabled = false
                System.out.printf(
                    "PRISM_STRICT_DENOISE_SUCCESS compute=%s moving=%s frames=%d rrBindings=%d%n",
                    CONVENTIONAL,
                    MOVING,
                    rrDisplayed,
                    strictSceneReplacements,
                )
                System.out.printf(
                    "PRISM_PRIMARY_SUCCESS traced=%d skippedWorld=%d skippedHand=%d captures=%d%n",
                    rendered,
                    worldsSkipped,
                    handSkipped,
                    saved.get(),
                )
                mc.stop()
            }
        }
    }
}
