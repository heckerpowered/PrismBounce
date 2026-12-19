package prism.primary

import com.mojang.renderpearl.backend.vulkan.VulkanFeatureSets
import com.mojang.renderpearl.backend.vulkan.VulkanPhysicalDevice
import com.mojang.renderpearl.backend.vulkan.init.*
import org.lwjgl.system.MemoryStack
import org.lwjgl.vulkan.*

internal fun enableSharc(current: FeatureSet, physical: VulkanPhysicalDevice): FeatureSet {
    if (
        System.getProperty("prism.native.scene") == null ||
            !java.lang.Boolean.getBoolean("prism.sharc") ||
            System.getProperty("prism.sharc.sdk") == null
    )
        return current
    MemoryStack.stackPush().use { s ->
        val v11 = VkPhysicalDeviceVulkan11Features.calloc(s).`sType$Default`()
        val v12 = VkPhysicalDeviceVulkan12Features.calloc(s).`sType$Default`().pNext(v11.address())
        val traits = VkPhysicalDeviceFeatures2.calloc(s).`sType$Default`().pNext(v12.address())
        VK11.vkGetPhysicalDeviceFeatures2(physical.vkPhysicalDevice(), traits)
        val properties = VkPhysicalDeviceProperties.calloc(s)
        VK10.vkGetPhysicalDeviceProperties(physical.vkPhysicalDevice(), properties)
        if (
            properties.apiVersion() < VK12.VK_API_VERSION_1_2 ||
                !traits.features().shaderInt64() ||
                !v12.shaderBufferInt64Atomics() ||
                !v12.bufferDeviceAddress() ||
                !v12.shaderFloat16() ||
                !v11.storageBuffer16BitAccess()
        ) {
            System.out.println(
                "PRISM_SHARC_UNAVAILABLE: shaderInt64/bufferInt64Atomics/BDA/float16/storage16 prerequisites"
            )
            return current
        }
        val result =
            current.composite(
                FeatureSet(
                    "PrismBounce SHaRC",
                    java.util.Set.of(),
                    java.util.Set.of(
                        VulkanFeature(VulkanFeatureSets.VK10_FEATURES_STRUCT, "shaderInt64"),
                        VulkanFeature(
                            VulkanFeatureSets.VK12_FEATURES_STRUCT,
                            "shaderBufferInt64Atomics",
                        ),
                        VulkanFeature(
                            VulkanFeatureSets.VK12_FEATURES_STRUCT,
                            "bufferDeviceAddress",
                        ),
                        VulkanFeature(VulkanFeatureSets.VK12_FEATURES_STRUCT, "shaderFloat16"),
                        VulkanFeature(
                            VulkanPNextStruct(VkPhysicalDeviceVulkan11Features::class.java),
                            "storageBuffer16BitAccess",
                        ),
                    ),
                )
            )
        SharcDeviceFeatures.admit(physical.vkPhysicalDevice().address())
        return result
    }
}
