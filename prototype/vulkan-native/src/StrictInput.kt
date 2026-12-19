package prism.primary.mixin

import org.spongepowered.asm.mixin.Mixin
import org.spongepowered.asm.mixin.injection.At
import org.spongepowered.asm.mixin.injection.Inject
import prism.primary.NativeReconstruction
import prism.primary.PrimaryWorld

@Mixin(value = [me.snowmii.dlss.render.FrameEvaluation::class], remap = false)
abstract class StrictInput {
    @Inject(method = ["evaluateFrame"], at = [At("HEAD")], cancellable = true, require = 1)
    private fun gate(
        cir: org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable<Boolean>
    ) {
        if (PrimaryWorld.replaceWorld() && !NativeReconstruction.hasGuides()) {
            cir.setReturnValue(false)
        }
    }

    @org.spongepowered.asm.mixin.injection.ModifyVariable(
        method = ["evaluateFrame"],
        at = [At("HEAD")],
        argsOnly = true,
        ordinal = 0,
        require = 1,
    )
    private fun strictScene(
        vanilla: me.snowmii.dlss.render.SceneResources
    ): me.snowmii.dlss.render.SceneResources =
        if (NativeReconstruction.hasGuides()) NativeReconstruction.strictScene() else vanilla

    @org.spongepowered.asm.mixin.injection.ModifyVariable(
        method = ["evaluateFrame"],
        at = [At("HEAD")],
        argsOnly = true,
        ordinal = 0,
        require = 1,
    )
    private fun primaryJitter(
        vanilla: me.snowmii.dlss.render.DlssJitterOffset
    ): me.snowmii.dlss.render.DlssJitterOffset = NativeReconstruction.frameJitter(vanilla)
}
