package prism.primary.mixin;

import net.minecraft.client.renderer.GameRenderer;
import net.minecraft.client.renderer.LevelRenderer;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;
import prism.primary.PrimaryWorld;

@Mixin(LevelRenderer.class)
abstract class SkipWorld {
    @Inject(method="render",at=@At("HEAD"),cancellable=true,require=1)
    private void skip(CallbackInfo ci) {
        if(PrimaryWorld.replaceWorld()){PrimaryWorld.render(net.minecraft.client.Minecraft.getInstance().gameRenderer);ci.cancel();}
    }
}

@Mixin(GameRenderer.class)
abstract class ShowPrimary {
    @Inject(method="renderItemInHand",at=@At("HEAD"),cancellable=true,require=1)
    private void skipHand(CallbackInfo ci){
        if(PrimaryWorld.replaceWorld()){ci.cancel();}
    }
    @Inject(method="render",at=@At("TAIL"),require=1)
    private void capture(CallbackInfo ci){PrimaryWorld.frameEnd();}
}

@Mixin(net.minecraft.client.Minecraft.class)
abstract class CloseNativeRenderer {
    @Inject(method="close",at=@At("HEAD"),require=1)
    private void release(CallbackInfo ci){PrimaryWorld.release();}
}

@Mixin(value=me.snowmii.dlss.render.FrameEvaluation.class,remap=false)
abstract class StrictInput {
    @Inject(method="evaluateFrame",at=@At("HEAD"),cancellable=true,require=1)
    private void gate(org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable<Boolean> cir){
        if(PrimaryWorld.replaceWorld()&&!PrimaryWorld.hasGuides())cir.setReturnValue(false);
    }
    @org.spongepowered.asm.mixin.injection.ModifyVariable(method="evaluateFrame",at=@At("HEAD"),argsOnly=true,ordinal=0,require=1)
    private me.snowmii.dlss.render.SceneResources strictScene(me.snowmii.dlss.render.SceneResources vanilla){
        return PrimaryWorld.hasGuides()?PrimaryWorld.strictScene():vanilla;
    }
    @org.spongepowered.asm.mixin.injection.ModifyVariable(method="evaluateFrame",at=@At("HEAD"),argsOnly=true,ordinal=0,require=1)
    private me.snowmii.dlss.render.DlssJitterOffset centeredRays(me.snowmii.dlss.render.DlssJitterOffset vanilla){
        if(!PrimaryWorld.hasGuides())return vanilla;
        return new me.snowmii.dlss.render.DlssJitterOffset(vanilla.getIndex(),0,0,vanilla.getRenderDimensions());
    }
}
