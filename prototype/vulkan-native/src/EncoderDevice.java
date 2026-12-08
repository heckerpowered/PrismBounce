package prism.primary.mixin;
import com.mojang.renderpearl.backend.vulkan.*;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.gen.Accessor;
@Mixin(VulkanCommandEncoder.class)
public interface EncoderDevice {
    @Accessor("device") VulkanDevice prismPrefixDevice();
}
