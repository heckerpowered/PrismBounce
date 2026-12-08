package prism.primary.mixin;

import com.mojang.renderpearl.backend.vulkan.VulkanCommandEncoder;
import com.mojang.renderpearl.backend.vulkan.VulkanGpuSurface;
import com.mojang.renderpearl.backend.vulkan.VulkanDevice;
import me.snowmii.dlss.api.ImageBinding;
import me.snowmii.dlss.render.FrameEvaluation;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.gen.Accessor;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Coerce;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;
import prism.primary.NativeTelemetry;

@Mixin(VulkanGpuSurface.class)
abstract class NativePresentMarker {
    @Inject(method="present",at=@At("TAIL"),require=1)
    private void prismPresent(CallbackInfo ci){NativeTelemetry.presented();}
}

@Mixin(value=FrameEvaluation.class,remap=false)
abstract class NativeRrMarker {
    @Inject(method="recordEvaluation",at=@At("HEAD"),require=0)
    private void prismRrStart(long command,@Coerce Object frame,ImageBinding color,ImageBinding depth,boolean useRr,boolean reset,CallbackInfoReturnable<Boolean> ci){
        if(useRr)NativeTelemetry.nativeRr(command,true);
    }
    @Inject(method="recordEvaluation",at=@At("RETURN"),require=0)
    private void prismRrEnd(long command,@Coerce Object frame,ImageBinding color,ImageBinding depth,boolean useRr,boolean reset,CallbackInfoReturnable<Boolean> ci){
        if(useRr)NativeTelemetry.nativeRr(command,false);
    }
}
