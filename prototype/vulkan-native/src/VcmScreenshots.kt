package prism.primary

import com.mojang.blaze3d.pipeline.RenderTarget
import com.mojang.blaze3d.pipeline.TextureTarget
import com.mojang.renderpearl.api.GpuFormat
import com.mojang.renderpearl.backend.vulkan.VulkanGpuTexture
import java.io.File
import java.util.ArrayDeque
import java.util.function.Consumer
import net.minecraft.client.Screenshot
import net.minecraft.network.chat.Component
import org.lwjgl.vulkan.VkCommandBuffer

/**
 * Render-thread F2 queue. Only one request allocates GPU storage. Queued requests hold a copy of
 * the camera at the time the key was pressed.
 */
class VcmScreenshots {
    @JvmRecord
    private data class Request(
        val directory: File,
        val message: Consumer<Component>,
        val camera: ByteArray,
        val width: Int,
        val height: Int,
    ) {
        fun fail(reason: String) {
            message.accept(Component.translatable("screenshot.failure", reason))
        }
    }

    private class Capture : AutoCloseable {
        @JvmField val request: Request
        @JvmField val renderer: PrimaryCompute
        @JvmField val target: TextureTarget
        @JvmField var step: Int = 0
        @JvmField var complete: Boolean = false

        @Throws(Exception::class)
        constructor(request: Request, source: PrimaryCompute?, scene: IntArray) {
            this.request = request
            target =
                TextureTarget(
                    "PrismBounce F2",
                    request.width,
                    request.height,
                    GpuFormat.RGBA8_UNORM,
                    null,
                )
            try {
                if (target.getColorTexture() !is VulkanGpuTexture)
                    throw IllegalStateException("F2 requires a Vulkan color texture")
                renderer = source!!.photograph(request.width, request.height, scene)
            } catch (failure: Throwable) {
                if (failure !is Exception && failure !is Error) throw failure
                target.destroyBuffers()
                throw failure
            }
        }

        override fun close() {
            renderer.close()
            target.destroyBuffers()
        }
    }

    private val queued: ArrayDeque<Request> = ArrayDeque<VcmScreenshots.Request>()
    private var active: Capture? = null

    fun request(
        view: PrimaryCompute?,
        directory: File,
        target: RenderTarget,
        message: Consumer<Component>,
    ) {
        queued.addLast(
            Request(directory, message, view!!.snapshotCamera(), target.width, target.height)
        )
    }

    fun pending(): Boolean = active != null || queued.isNotEmpty()

    fun prepare(source: PrimaryCompute?, scene: IntArray) {
        if (active != null || queued.isEmpty()) return
        val request = queued.removeFirst()
        try {
            active = Capture(request, source, scene)
        } catch (failure: Exception) {
            if (
                failure is PrimaryCompute.VulkanFailure &&
                    failure.result == org.lwjgl.vulkan.VK10.VK_ERROR_DEVICE_LOST
            )
                throw failure
            System.out.printf("PRISM_F2_FAILED reason=%s%n", failure)
            request.fail("PrismBounce VCM: " + failure.message)
        }
    }

    fun trace(producer: VkCommandBuffer) {
        val capture = active ?: return
        capture.complete =
            capture.renderer.recordPhoto(producer, capture.request.camera, capture.step++)
    }

    fun copy(graphics: VkCommandBuffer) {
        val capture = active ?: return
        if (!capture.complete) return
        val color = capture.target.getColorTexture() as VulkanGpuTexture
        capture.renderer.copyToMain(graphics, color.vkImage())
    }

    fun publish(afterFrame: MutableList<Runnable>) {
        val done = active ?: return
        if (!done.complete) return
        active = null
        // The original screenshot helper enqueues the texture readback and
        // handles filename selection, image encoding and the chat callback.
        afterFrame.add(done::close)
        Screenshot.grab(done.request.directory, done.target, done.request.message)
    }

    /** Called after device idle, before the borrowed scene is released. */
    fun cancel() {
        if (active != null) {
            active!!.close()
            queued.addFirst(active!!.request)
            active = null
        }
        while (queued.isNotEmpty()) {
            queued.removeFirst().fail("PrismBounce scene or output changed")
        }
    }
}
