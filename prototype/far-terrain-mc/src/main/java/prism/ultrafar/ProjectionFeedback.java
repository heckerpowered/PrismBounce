package prism.ultrafar;

import com.mojang.renderpearl.backend.opengl.GlTexture;
import java.io.IOException;
import java.nio.file.*;
import java.util.Locale;
import net.minecraft.client.Minecraft;
import org.joml.Matrix4f;
import org.lwjgl.opengl.*;
import org.lwjgl.system.MemoryUtil;

/** Opt-in render-thread capture of the opaque and cutout winners for a fixed view. */
public final class ProjectionFeedback {
    private static final String PREFIX = System.getProperty("prism.far.feedback");
    private static int phase = -1;
    private static boolean pending, finished;
    private static String camera;

    private ProjectionFeedback() {}

    public static Matrix4f projection(Matrix4f projection) {
        if (PREFIX == null || finished || ExactTerrain.feedbackSource() == null) return projection;
        var mc = Minecraft.getInstance();
        if (camera == null && (!Files.isRegularFile(Path.of(PREFIX + ".start")) || !mc.levelRenderer.hasRenderedAllSections())) return projection;
        var cam = mc.gameRenderer.gameRenderState().levelRenderState.cameraRenderState;
        var target = mc.gameRenderer.mainRenderTarget();
        var server = mc.getSingleplayerServer();
        if (server == null || !(target.getColorTexture() instanceof GlTexture)) return projection;
        double fov = Math.toDegrees(2 * Math.atan(1 / (double)projection.m11()));
        String key = String.format(Locale.ROOT,
                "{\"eye\":[%.9f,%.9f,%.9f],\"yaw\":%.7f,\"pitch\":%.7f,\"verticalFov\":%.7f,\"width\":%d,\"height\":%d,\"seed\":%d,\"projectionM22\":%.12f,\"projectionM32\":%.12f,\"sourceSha256\":\"%s\"}",
                cam.pos.x, cam.pos.y, cam.pos.z, cam.yRot, cam.xRot, fov, target.width, target.height,
                server.overworld().getSeed(), projection.m22(), projection.m32(), ExactTerrain.feedbackSource());
        key = key.substring(0, key.length()-1) + ",\"rotation\":" + java.util.Arrays.toString(cam.viewRotationMatrix.get(new float[16]))
                + ",\"projection\":" + java.util.Arrays.toString(projection.get(new float[16])) + "}";
        if (camera != null && !camera.equals(key)) {
            finished = true;
            pending = false;
            System.err.println("PRISM_FEEDBACK camera changed during capture");
            return projection;
        }
        camera = key;
        pending = true;
        if (phase < 0) return projection;
        float dx = ((phase % 4 + .5f) / 4 - .5f) * 2 / target.width;
        float dy = ((phase / 4 + .5f) / 4 - .5f) * 2 / target.height;
        return new Matrix4f(projection).m20(projection.m20() + dx).m21(projection.m21() - dy);
    }

    public static void readOpaque() {
        if (!pending) return;
        pending = false;
        var target = Minecraft.getInstance().gameRenderer.mainRenderTarget();
        var pixels = MemoryUtil.memAlloc(Math.multiplyExact(4, Math.multiplyExact(target.width, target.height)));
        int binding = GL11.glGetInteger(GL11.GL_TEXTURE_BINDING_2D);
        int pack = GL11.glGetInteger(GL21.GL_PIXEL_PACK_BUFFER_BINDING);
        String base = PREFIX + (phase < 0 ? "" : "-s" + phase);
        try {
            GL15.glBindBuffer(GL21.GL_PIXEL_PACK_BUFFER, 0);
            GL11.glBindTexture(GL11.GL_TEXTURE_2D, ((GlTexture)target.getColorTexture()).glId());
            GL11.glGetTexImage(GL11.GL_TEXTURE_2D, 0, GL11.GL_RGBA, GL11.GL_UNSIGNED_BYTE, pixels);
            byte[] bytes = new byte[pixels.remaining()];
            pixels.get(bytes);
            Files.write(Path.of(base + "-terrain.rgba"), bytes, StandardOpenOption.CREATE_NEW);
            if (Boolean.getBoolean("prism.far.feedbackDepth")) {
                pixels.clear();
                GL11.glBindTexture(GL11.GL_TEXTURE_2D, ((GlTexture)target.getDepthTexture()).glId());
                GL11.glGetTexImage(GL11.GL_TEXTURE_2D, 0, GL11.GL_DEPTH_COMPONENT, GL11.GL_FLOAT, pixels);
                pixels.get(bytes);
                Files.write(Path.of(base + "-opaque.f32"), bytes, StandardOpenOption.CREATE_NEW);
            }
            Files.writeString(Path.of(base + "-camera.json"), camera, StandardOpenOption.CREATE_NEW);
            if (++phase == 16) {
                finished = true;
                System.out.println("PRISM_FEEDBACK captured all 17 phases at " + PREFIX);
            }
        } catch (IOException e) {
            finished = true;
            System.err.println("PRISM_FEEDBACK capture failed at " + base + " " + e);
        } finally {
            GL11.glBindTexture(GL11.GL_TEXTURE_2D, binding);
            GL15.glBindBuffer(GL21.GL_PIXEL_PACK_BUFFER, pack);
            MemoryUtil.memFree(pixels);
        }
    }
}
