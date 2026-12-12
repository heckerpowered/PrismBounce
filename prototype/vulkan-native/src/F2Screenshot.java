package prism.primary.mixin;

import java.io.File;
import java.util.function.Consumer;
import com.mojang.blaze3d.pipeline.RenderTarget;
import net.minecraft.client.Screenshot;
import net.minecraft.network.chat.Component;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Redirect;
import prism.primary.PrimaryWorld;

@Mixin(Screenshot.class)
abstract class F2Screenshot {
    // Only intercept the normal screenshot key. Panorama shots and other
    // callers of grab(File, ...) continue through the vanilla implementation.
    @Redirect(method="grab(Lnet/minecraft/client/Minecraft;Z)V", require=1,
        at=@At(value="INVOKE", target="Lnet/minecraft/client/Screenshot;grab(Ljava/io/File;Lcom/mojang/blaze3d/pipeline/RenderTarget;Ljava/util/function/Consumer;)V"))
    private static void prism$capture(File directory, RenderTarget target, Consumer<Component> message) {
        if (!PrimaryWorld.requestPhoto(directory, target, message)) Screenshot.grab(directory, target, message);
    }
}
