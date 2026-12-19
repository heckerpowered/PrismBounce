package prism.primary.mixin

import net.minecraft.client.renderer.GameRenderer
import net.minecraft.client.renderer.LevelRenderer
import org.spongepowered.asm.mixin.Mixin
import org.spongepowered.asm.mixin.injection.At
import org.spongepowered.asm.mixin.injection.Inject
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo
import prism.primary.PrimaryWorld

@Mixin(LevelRenderer::class)
abstract class SkipWorld {
    @Inject(method = ["render"], at = [At("HEAD")], cancellable = true, require = 1)
    private fun skip(ci: CallbackInfo) {
        if (PrimaryWorld.replaceWorld()) {
            PrimaryWorld.skippedWorld()
            PrimaryWorld.render(net.minecraft.client.Minecraft.getInstance().gameRenderer)
            ci.cancel()
        }
    }
}

@Mixin(GameRenderer::class)
abstract class ShowPrimary {
    @Inject(method = ["renderItemInHand"], at = [At("HEAD")], cancellable = true, require = 1)
    private fun skipHand(ci: CallbackInfo) {
        if (PrimaryWorld.replaceWorld()) {
            PrimaryWorld.skippedHand()
            ci.cancel()
        }
    }

    @Inject(method = ["render"], at = [At("TAIL")], require = 1)
    private fun capture(ci: CallbackInfo) {
        PrimaryWorld.frameEnd()
    }
}

@Mixin(value = [me.snowmii.dlss.render.FrameEvaluation::class], remap = false)
abstract class StrictInput {
    @Inject(method = ["evaluateFrame"], at = [At("HEAD")], cancellable = true, require = 1)
    private fun gate(
        cir: org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable<Boolean>
    ) {
        if (PrimaryWorld.replaceWorld() && !PrimaryWorld.hasGuides()) {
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
        if (PrimaryWorld.hasGuides()) PrimaryWorld.strictScene() else vanilla

    @org.spongepowered.asm.mixin.injection.ModifyVariable(
        method = ["evaluateFrame"],
        at = [At("HEAD")],
        argsOnly = true,
        ordinal = 0,
        require = 1,
    )
    private fun centeredRays(
        vanilla: me.snowmii.dlss.render.DlssJitterOffset
    ): me.snowmii.dlss.render.DlssJitterOffset {
        if (!PrimaryWorld.hasGuides()) return vanilla
        return me.snowmii.dlss.render.DlssJitterOffset(
            vanilla.index,
            0f,
            0f,
            vanilla.renderDimensions,
        )
    }
}
