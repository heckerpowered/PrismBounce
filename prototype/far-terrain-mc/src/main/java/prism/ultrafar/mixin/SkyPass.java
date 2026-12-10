package prism.ultrafar.mixin;
import prism.ultrafar.FarRenderer;
import com.mojang.blaze3d.pipeline.RenderTarget;
import com.mojang.renderpearl.api.buffers.GpuBufferSlice;
import net.minecraft.client.renderer.SkyRenderer;
import net.minecraft.client.renderer.state.level.SkyRenderState;
import org.spongepowered.asm.mixin.*;
import org.spongepowered.asm.mixin.injection.*;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;
@Mixin(SkyRenderer.class)
abstract class SkyPass {
    @Shadow @Final private RenderTarget renderTarget;
    @Inject(method="render",at=@At("RETURN"))
    private void afterSky(GpuBufferSlice fog,SkyRenderState sky,CallbackInfo ci){FarRenderer.draw(renderTarget,sky,fog);}
    @Inject(method="close",at=@At("HEAD"))
    private void closeFar(CallbackInfo ci){FarRenderer.close();}
}
