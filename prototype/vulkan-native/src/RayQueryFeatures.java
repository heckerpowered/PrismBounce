package prism.primary.mixin;

import com.mojang.renderpearl.backend.vulkan.VulkanBackend;
import com.mojang.renderpearl.backend.vulkan.VulkanPhysicalDevice;
import com.mojang.renderpearl.backend.vulkan.init.FeatureSet;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.ModifyVariable;
import prism.primary.RayQueryFeaturesKt;

// Mixin requires a static handler on the mixin class itself.
@Mixin(VulkanBackend.class)
abstract class RayQueryFeatures {
    @ModifyVariable(
        method = "createDevice(Lcom/mojang/renderpearl/backend/vulkan/init/FeatureSet;Lcom/mojang/renderpearl/backend/vulkan/VulkanPhysicalDevice;)Lorg/lwjgl/vulkan/VkDevice;",
        at = @At("HEAD"), argsOnly = true, ordinal = 0, require = 1
    )
    private static FeatureSet prism$enableRayQuery(
            FeatureSet current, FeatureSet original, VulkanPhysicalDevice physical) {
        return RayQueryFeaturesKt.enableRayQuery(current, physical);
    }
}
