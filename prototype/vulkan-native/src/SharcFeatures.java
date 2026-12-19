package prism.primary.mixin;

import com.mojang.renderpearl.backend.vulkan.VulkanBackend;
import com.mojang.renderpearl.backend.vulkan.VulkanPhysicalDevice;
import com.mojang.renderpearl.backend.vulkan.init.FeatureSet;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.ModifyVariable;
import prism.primary.SharcFeaturesKt;

// Mixin requires a static handler on the mixin class itself.
@Mixin(VulkanBackend.class)
abstract class SharcFeatures {
    @ModifyVariable(
        method = "createDevice(Lcom/mojang/renderpearl/backend/vulkan/init/FeatureSet;Lcom/mojang/renderpearl/backend/vulkan/VulkanPhysicalDevice;)Lorg/lwjgl/vulkan/VkDevice;",
        at = @At("HEAD"), argsOnly = true, ordinal = 0, require = 1
    )
    private static FeatureSet prism$enableSharc(
            FeatureSet current, FeatureSet original, VulkanPhysicalDevice physical) {
        return SharcFeaturesKt.enableSharc(current, physical);
    }
}
