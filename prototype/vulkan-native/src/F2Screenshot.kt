package prism.primary.mixin

import com.mojang.blaze3d.platform.InputConstants
import net.minecraft.SharedConstants
import net.minecraft.client.Minecraft
import org.spongepowered.asm.mixin.Mixin
import org.spongepowered.asm.mixin.injection.At
import org.spongepowered.asm.mixin.injection.Inject
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable
import prism.primary.PrimaryWorld

@Mixin(Minecraft::class)
abstract class F2Screenshot {
    @Inject(
        method = ["handleGlobalKeyPress(Lcom/mojang/blaze3d/platform/InputConstants\$Key;Z)Z"],
        at =
            [
                At(
                    value = "INVOKE",
                    target =
                        "Lnet/minecraft/client/Screenshot;grab(Lnet/minecraft/client/Minecraft;Z)V",
                )
            ],
        cancellable = true,
        require = 1,
    )
    private fun `prism$capture`(
        key: InputConstants.Key,
        alternate: Boolean,
        result: CallbackInfoReturnable<Boolean>,
    ) {
        if (alternate && SharedConstants.DEBUG_PANORAMA_SCREENSHOT) return
        // Mixin merges this handler into Minecraft before the first call.
        if (PrimaryWorld.requestPhoto(Minecraft::class.java.cast(this))) {
            result.setReturnValue(true)
        }
    }
}
