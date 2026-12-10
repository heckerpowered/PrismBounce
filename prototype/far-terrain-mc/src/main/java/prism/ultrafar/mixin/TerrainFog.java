package prism.ultrafar.mixin;

import net.minecraft.client.renderer.fog.FogData;
import net.minecraft.client.renderer.fog.FogRenderer;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.ModifyVariable;
import prism.ultrafar.FarRenderer;

@Mixin(FogRenderer.class)
abstract class TerrainFog {
    @ModifyVariable(method = "updateBuffer(Lnet/minecraft/client/renderer/fog/FogData;)V", at = @At("HEAD"), argsOnly = true)
    private FogData extendTerrainDistance(FogData vanilla) {
        return FarRenderer.terrainFog(vanilla);
    }
}
