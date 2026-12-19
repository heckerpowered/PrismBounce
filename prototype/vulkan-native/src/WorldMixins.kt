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
            ci.cancel()
        }
    }

    @Inject(method = ["render"], at = [At("TAIL")], require = 1)
    private fun capture(ci: CallbackInfo) {
        PrimaryWorld.frameEnd()
    }
}

@Mixin(net.minecraft.client.Minecraft::class)
abstract class CloseNativeRenderer {
    @Inject(method = ["close"], at = [At("HEAD")], require = 1)
    private fun release(ci: CallbackInfo) {
        PrimaryWorld.release()
    }
}
