package prism.primary;

import me.snowmii.dlss.api.ImageBinding;
import me.snowmii.dlss.api.RayReconstruction;
import me.snowmii.dlss.api.RayReconstructionGuides;
import me.snowmii.dlss.render.DlssJitterOffset;
import me.snowmii.dlss.render.SceneResources;
import net.fabricmc.api.ClientModInitializer;

/** Installs the patched mc-dlss output path in the full client only.
 * Guide handles belong to the renderer that produced this frame. */
public final class NativeReconstruction implements ClientModInitializer, PrimaryWorld.Reconstruction {
    private static RayReconstructionGuides guides;
    private static int jitter;
    private boolean active, previousEnabled;

    @Override public void onInitializeClient() {
        if (System.getProperty("prism.native.scene") == null) return;
        PrimaryWorld.installReconstruction(this);
        RayReconstruction.guides = () -> guides;
    }

    public static DlssJitterOffset frameJitter(DlssJitterOffset vanilla) {
        if (!hasGuides()) return vanilla;
        return new DlssJitterOffset(vanilla.getIndex(), SamplePattern.offset(jitter),
            SamplePattern.offset(jitter >>> 16), vanilla.getRenderDimensions());
    }

    public static boolean hasGuides() { return guides != null; }
    public static SceneResources strictScene() { return new SceneResources(guides.getNoisyColor(), guides.getDepth()); }

    @Override public boolean asyncRequested() { return AsyncRrOptions.requested(); }
    @Override public boolean frameGeneration() {
        var controls = me.snowmii.dlss.client.ClientRuntime.active().activeControls();
        return controls != null && controls.getFrameGenerationEnabled();
    }
    @Override public void resetHistory() { RayReconstruction.requestHistoryReset(); }
    @Override public void clearGuides() { guides = null; }

    private static ImageBinding guide(PrimaryCompute trace, int index) {
        var attachment = trace.binding(index);
        return new ImageBinding(attachment.view(), attachment.image(), attachment.format());
    }

    @Override public void publish(PrimaryCompute trace, int frame, boolean reset) {
        if (!active) {
            previousEnabled = RayReconstruction.enabled;
            active = true;
        }
        jitter = SamplePattern.jitter(frame);
        guides = new RayReconstructionGuides(guide(trace, 0), guide(trace, 1), guide(trace, 2), guide(trace, 3),
            (buffer, src, dst, w, h) -> {
                PrimaryWorld.displayed(RrDisplay.record(buffer, src, dst, w, h));
            }, new ImageBinding(0, 0, 0), reset, guide(trace, 4),
            TransportSettings.OPTICAL_MOTION ? guide(trace, 5) : null, null);
        RayReconstruction.enabled = true;
    }

    @Override public void closeDraw() {
        clearGuides();
        RrDisplay.close();
        if (active) {
            RayReconstruction.enabled = previousEnabled;
            active = false;
        }
    }
}
