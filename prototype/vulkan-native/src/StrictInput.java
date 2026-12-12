package prism.primary.mixin;

import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import prism.primary.NativeReconstruction;
import prism.primary.PrimaryWorld;

@Mixin(value=me.snowmii.dlss.render.FrameEvaluation.class,remap=false)
abstract class StrictInput {
    @Inject(method="evaluateFrame",at=@At("HEAD"),cancellable=true,require=1)
    private void gate(org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable<Boolean> cir){
        if(PrimaryWorld.replaceWorld()&&!NativeReconstruction.hasGuides())cir.setReturnValue(false);
    }
    @org.spongepowered.asm.mixin.injection.ModifyVariable(method="evaluateFrame",at=@At("HEAD"),argsOnly=true,ordinal=0,require=1)
    private me.snowmii.dlss.render.SceneResources strictScene(me.snowmii.dlss.render.SceneResources vanilla){
        return NativeReconstruction.hasGuides()?NativeReconstruction.strictScene():vanilla;
    }
    @org.spongepowered.asm.mixin.injection.ModifyVariable(method="evaluateFrame",at=@At("HEAD"),argsOnly=true,ordinal=0,require=1)
    private me.snowmii.dlss.render.DlssJitterOffset primaryJitter(me.snowmii.dlss.render.DlssJitterOffset vanilla){
        return NativeReconstruction.frameJitter(vanilla);
    }
}
