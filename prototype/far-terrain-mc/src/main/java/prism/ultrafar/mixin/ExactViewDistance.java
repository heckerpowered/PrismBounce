package prism.ultrafar.mixin;

import net.minecraft.client.Camera;
import net.minecraft.client.Options;
import net.minecraft.client.renderer.GameRenderer;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Redirect;
import prism.ultrafar.ExactTerrain;

@Mixin(Camera.class)
abstract class ExactViewDistance {
    @Redirect(method = "update", at = @At(value = "INVOKE", target = "Lnet/minecraft/client/Options;getEffectiveRenderDistance()I"))
    private int exactProjectionDistance(Options options) { return ExactTerrain.visualDistance(options); }
}

@Mixin(GameRenderer.class)
abstract class ExactFogDistance {
    @Redirect(method = "extractCamera", at = @At(value = "INVOKE", target = "Lnet/minecraft/client/Options;getEffectiveRenderDistance()I"))
    private int exactFogDistance(Options options) { return ExactTerrain.visualDistance(options); }
}
