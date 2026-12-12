package prism.primary.mixin;

import java.util.Set;
import com.mojang.renderpearl.backend.vulkan.VulkanBackend;
import com.mojang.renderpearl.backend.vulkan.VulkanFeatureSets;
import com.mojang.renderpearl.backend.vulkan.VulkanPhysicalDevice;
import com.mojang.renderpearl.backend.vulkan.init.*;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.vulkan.*;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.*;

@Mixin(VulkanBackend.class)
abstract class SharcFeatures {
    @ModifyVariable(method="createDevice(Lcom/mojang/renderpearl/backend/vulkan/init/FeatureSet;Lcom/mojang/renderpearl/backend/vulkan/VulkanPhysicalDevice;)Lorg/lwjgl/vulkan/VkDevice;",
        at=@At("HEAD"),argsOnly=true,ordinal=0,require=1)
    private static FeatureSet prism$enableSharc(FeatureSet current,FeatureSet original,VulkanPhysicalDevice physical){
        if(System.getProperty("prism.native.scene")==null || !Boolean.getBoolean("prism.sharc") || System.getProperty("prism.sharc.sdk")==null)return current;
        try(var s=MemoryStack.stackPush()){
            var v11=VkPhysicalDeviceVulkan11Features.calloc(s).sType$Default();
            var v12=VkPhysicalDeviceVulkan12Features.calloc(s).sType$Default().pNext(v11.address());
            var traits=VkPhysicalDeviceFeatures2.calloc(s).sType$Default().pNext(v12.address());
            VK11.vkGetPhysicalDeviceFeatures2(physical.vkPhysicalDevice(),traits);
            var properties=VkPhysicalDeviceProperties.calloc(s); VK10.vkGetPhysicalDeviceProperties(physical.vkPhysicalDevice(),properties);
            if(properties.apiVersion()<VK12.VK_API_VERSION_1_2 || !traits.features().shaderInt64()||!v12.shaderBufferInt64Atomics()||!v12.bufferDeviceAddress()||
               !v12.shaderFloat16()||!v11.storageBuffer16BitAccess()){
                System.out.println("PRISM_SHARC_UNAVAILABLE: shaderInt64/bufferInt64Atomics/BDA/float16/storage16 prerequisites");
                return current;
            }
            var result=current.composite(new FeatureSet("PrismBounce SHaRC",Set.of(),Set.of(
                new VulkanFeature(VulkanFeatureSets.VK10_FEATURES_STRUCT,"shaderInt64"),
                new VulkanFeature(VulkanFeatureSets.VK12_FEATURES_STRUCT,"shaderBufferInt64Atomics"),
                new VulkanFeature(VulkanFeatureSets.VK12_FEATURES_STRUCT,"bufferDeviceAddress"),
                new VulkanFeature(VulkanFeatureSets.VK12_FEATURES_STRUCT,"shaderFloat16"),
                new VulkanFeature(new VulkanPNextStruct(VkPhysicalDeviceVulkan11Features.class),"storageBuffer16BitAccess")
            )));
            prism.primary.SharcDeviceFeatures.admit(physical.vkPhysicalDevice().address());
            return result;
        }
    }
}
