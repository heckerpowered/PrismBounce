package prism.ultrafar.mixin;

import java.util.List;
import java.util.Map;
import net.minecraft.client.renderer.DynamicGpuData.ChunkSectionInfo;
import net.minecraft.client.renderer.LevelRenderer;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;
import prism.ultrafar.FarRenderer;

@Mixin(LevelRenderer.class)
abstract class SectionDraws {
    // Both direct and indirect section rendering use this list after validating their GPU slices.
    @Inject(method = "extractSectionDrawGroups", at = @At("RETURN"))
    private void captureSectionDraws(boolean sortTranslucent, List<ChunkSectionInfo> sections,
                                     Map<?, ?> groups, CallbackInfoReturnable<Integer> callback) {
        FarRenderer.captureOwnership((LevelRenderer) (Object) this, sections);
    }
}
