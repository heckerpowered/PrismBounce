package prism.primary.mixin;

import com.mojang.blaze3d.platform.InputConstants;
import net.minecraft.SharedConstants;
import net.minecraft.client.Minecraft;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;
import prism.primary.PrimaryWorld;

@Mixin(Minecraft.class)
abstract class F2Screenshot {
    // Intercept the screenshot key after Minecraft has matched its binding.
    // Direct Screenshot.grab calls (including the Minecraft overload) and
    // debug panoramas must never create a VCM job.
    @Inject(method="handleGlobalKeyPress(Lcom/mojang/blaze3d/platform/InputConstants$Key;Z)Z",
        at=@At(value="INVOKE", target="Lnet/minecraft/client/Screenshot;grab(Lnet/minecraft/client/Minecraft;Z)V"),
        cancellable=true, require=1)
    private void prism$capture(InputConstants.Key key, boolean alternate, CallbackInfoReturnable<Boolean> result) {
        if (alternate && SharedConstants.DEBUG_PANORAMA_SCREENSHOT) return;
        if (PrimaryWorld.requestPhoto((Minecraft)(Object)this)) result.setReturnValue(true);
    }
}
