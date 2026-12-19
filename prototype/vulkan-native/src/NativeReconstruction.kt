package prism.primary

import me.snowmii.dlss.api.ImageBinding
import me.snowmii.dlss.api.RayReconstruction
import me.snowmii.dlss.api.RayReconstructionGuides
import me.snowmii.dlss.render.DlssJitterOffset
import me.snowmii.dlss.render.SceneResources
import net.fabricmc.api.ClientModInitializer

/**
 * Installs the patched mc-dlss output path in the full client only. Guide handles belong to the
 * renderer that produced this frame.
 */
class NativeReconstruction : ClientModInitializer, PrimaryWorld.Reconstruction {
    private var active: Boolean = false
    private var previousEnabled: Boolean = false

    override fun onInitializeClient() {
        if (System.getProperty("prism.native.scene") == null) return
        PrimaryWorld.installReconstruction(this)
        RayReconstruction.guides = { guides }
    }

    override fun asyncRequested(): Boolean = AsyncRrOptions.requested()

    override fun frameGeneration(): Boolean {
        val controls = me.snowmii.dlss.client.ClientRuntime.active().activeControls()
        return controls != null && controls.frameGenerationEnabled
    }

    override fun resetHistory() {
        RayReconstruction.requestHistoryReset()
    }

    override fun clearGuides() {
        guides = null
    }

    override fun publish(trace: PrimaryCompute, frame: Int, reset: Boolean) {
        if (!active) {
            previousEnabled = RayReconstruction.enabled
            active = true
        }
        jitter = SamplePattern.jitter(frame)
        guides =
            RayReconstructionGuides(
                guide(trace, 0),
                guide(trace, 1),
                guide(trace, 2),
                guide(trace, 3),
                { buffer, src, dst, w, h ->
                    PrimaryWorld.displayed(RrDisplay.record(buffer, src, dst, w, h))
                },
                ImageBinding(0L, 0L, 0),
                reset,
                guide(trace, 4),
                if (trace.hasOpticalMotion()) guide(trace, 5) else null,
                null,
            )
        RayReconstruction.enabled = true
    }

    override fun closeDraw() {
        clearGuides()
        RrDisplay.close()
        if (active) {
            RayReconstruction.enabled = previousEnabled
            active = false
        }
    }

    companion object {
        private var guides: RayReconstructionGuides? = null
        private var jitter: Int = 0

        @JvmStatic
        fun frameJitter(vanilla: DlssJitterOffset): DlssJitterOffset {
            if (!hasGuides()) return vanilla
            return DlssJitterOffset(
                vanilla.index,
                SamplePattern.offset(jitter),
                SamplePattern.offset(jitter ushr 16),
                vanilla.renderDimensions,
            )
        }

        @JvmStatic fun hasGuides(): Boolean = guides != null

        @JvmStatic
        fun strictScene(): SceneResources = SceneResources(guides!!.noisyColor, guides!!.depth!!)

        private fun guide(trace: PrimaryCompute, index: Int): ImageBinding {
            val attachment = trace.binding(index)
            return ImageBinding(attachment.view, attachment.image, attachment.format)
        }
    }
}
