package prism.primary;

import java.io.File;
import java.util.ArrayDeque;
import java.util.List;
import java.util.function.Consumer;
import com.mojang.blaze3d.pipeline.RenderTarget;
import com.mojang.blaze3d.pipeline.TextureTarget;
import com.mojang.renderpearl.api.GpuFormat;
import com.mojang.renderpearl.backend.vulkan.VulkanGpuTexture;
import net.minecraft.client.Screenshot;
import net.minecraft.network.chat.Component;
import org.lwjgl.vulkan.VkCommandBuffer;

/** Render-thread F2 queue. Only one request allocates GPU storage. Queued
 * requests hold a copy of the camera at the time the key was pressed. */
final class VcmScreenshots {
    private record Request(File directory, Consumer<Component> message, byte[] camera, int width, int height) {
        void fail(String reason) { message.accept(Component.translatable("screenshot.failure", reason)); }
    }

    private static final class Capture implements AutoCloseable {
        final Request request;
        final PrimaryCompute renderer;
        final TextureTarget target;
        int iteration;
        boolean complete;

        Capture(Request request, PrimaryCompute source, int[] scene) throws Exception {
            this.request = request;
            target = new TextureTarget("PrismBounce F2", request.width, request.height, GpuFormat.RGBA8_UNORM, null);
            try {
                if (!(target.getColorTexture() instanceof VulkanGpuTexture))
                    throw new IllegalStateException("F2 requires a Vulkan color texture");
                renderer = source.photograph(request.width, request.height, scene);
            } catch (Exception | Error failure) {
                target.destroyBuffers();
                throw failure;
            }
        }

        @Override public void close() {
            renderer.close();
            target.destroyBuffers();
        }
    }

    private final ArrayDeque<Request> queued = new ArrayDeque<>();
    private Capture active;

    void request(PrimaryCompute view, File directory, RenderTarget target, Consumer<Component> message) {
        queued.addLast(new Request(directory, message, view.snapshotCamera(), target.width, target.height));
    }

    boolean pending() { return active != null || !queued.isEmpty(); }

    void prepare(PrimaryCompute source, int[] scene) {
        if (active != null || queued.isEmpty()) return;
        var request = queued.removeFirst();
        try {
            active = new Capture(request, source, scene);
        } catch (Exception failure) {
            if (failure instanceof PrimaryCompute.VulkanFailure vk && vk.result == org.lwjgl.vulkan.VK10.VK_ERROR_DEVICE_LOST)
                throw vk;
            System.out.printf("PRISM_F2_FAILED reason=%s%n", failure);
            request.fail("PrismBounce VCM: " + failure.getMessage());
        }
    }

    void trace(VkCommandBuffer producer) {
        if (active == null) return;
        active.complete = active.renderer.recordPhoto(producer, active.request.camera, ++active.iteration);
    }

    void copy(VkCommandBuffer graphics) {
        if (active == null || !active.complete) return;
        var color = (VulkanGpuTexture)active.target.getColorTexture();
        active.renderer.copyToMain(graphics, color.vkImage());
    }

    void publish(List<Runnable> afterFrame) {
        if (active == null || !active.complete) return;
        Capture done = active;
        active = null;
        // The original screenshot helper enqueues the texture readback and
        // handles filename selection, image encoding and the chat callback.
        afterFrame.add(done::close);
        Screenshot.grab(done.request.directory, done.target, done.request.message);
    }

    /** Called after device idle, before the borrowed scene is released. */
    void cancel() {
        if (active != null) {
            active.close();
            queued.addFirst(active.request);
            active = null;
        }
        while (!queued.isEmpty()) queued.removeFirst().fail("PrismBounce scene or output changed");
    }
}
