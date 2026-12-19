package prism.primary

import com.mojang.renderpearl.backend.vulkan.VulkanFeatureSets
import com.mojang.renderpearl.backend.vulkan.VulkanPhysicalDevice
import com.mojang.renderpearl.backend.vulkan.init.*
import java.util.HashSet
import org.lwjgl.system.MemoryStack
import org.lwjgl.vulkan.*
import org.lwjgl.vulkan.KHRAccelerationStructure.*
import org.lwjgl.vulkan.KHRDeferredHostOperations.*
import org.lwjgl.vulkan.KHRRayQuery.*

internal fun enableRayQuery(current: FeatureSet, physical: VulkanPhysicalDevice): FeatureSet {
    if (System.getProperty("prism.native.scene") == null) return current
    val requested = RayVariants.requested()
    if (NativeRayData.mode() == NativeRayData.Mode.Software) return current
    val extensions =
        HashSet<String>(
            java.util.Set.of(
                VK_KHR_ACCELERATION_STRUCTURE_EXTENSION_NAME,
                VK_KHR_RAY_QUERY_EXTENSION_NAME,
                VK_KHR_DEFERRED_HOST_OPERATIONS_EXTENSION_NAME,
            )
        )
    val missing = physical.getMissingExtensions(extensions)
    if (!missing.isEmpty()) {
        System.out.printf("PRISM_NATIVE_RAYS_UNAVAILABLE extensions=%s%n", missing)
        return current
    }
    MemoryStack.stackPush().use { s ->
        val ray = VkPhysicalDeviceRayQueryFeaturesKHR.calloc(s).`sType$Default`()
        val acceleration =
            VkPhysicalDeviceAccelerationStructureFeaturesKHR.calloc(s)
                .`sType$Default`()
                .pNext(ray.address())
        val vk12 =
            VkPhysicalDeviceVulkan12Features.calloc(s)
                .`sType$Default`()
                .pNext(acceleration.address())
        VK11.vkGetPhysicalDeviceFeatures2(
            physical.vkPhysicalDevice(),
            VkPhysicalDeviceFeatures2.calloc(s).`sType$Default`().pNext(vk12.address()),
        )
        if (
            !ray.rayQuery() || !acceleration.accelerationStructure() || !vk12.bufferDeviceAddress()
        ) {
            System.out.println("PRISM_NATIVE_RAYS_UNAVAILABLE missing required feature bits")
            return current
        }
        val features =
            HashSet<VulkanFeature>(
                java.util.Set.of(
                    VulkanFeature(VulkanFeatureSets.VK12_FEATURES_STRUCT, "bufferDeviceAddress"),
                    VulkanFeature(
                        VulkanPNextStruct(
                            VkPhysicalDeviceAccelerationStructureFeaturesKHR::class.java
                        ),
                        "accelerationStructure",
                    ),
                    VulkanFeature(
                        VulkanPNextStruct(VkPhysicalDeviceRayQueryFeaturesKHR::class.java),
                        "rayQuery",
                    ),
                )
            )
        if (requested.partitioned) {
            val name =
                NVPartitionedAccelerationStructure
                    .VK_NV_PARTITIONED_ACCELERATION_STRUCTURE_EXTENSION_NAME
            val feature =
                VkPhysicalDevicePartitionedAccelerationStructureFeaturesNV.calloc(s)
                    .`sType$Default`()
            if (physical.hasDeviceExtension(name)) {
                VK11.vkGetPhysicalDeviceFeatures2(
                    physical.vkPhysicalDevice(),
                    VkPhysicalDeviceFeatures2.calloc(s).`sType$Default`().pNext(feature.address()),
                )
            }
            if (feature.partitionedAccelerationStructure()) {
                extensions.add(name)
                features.add(
                    VulkanFeature(
                        VulkanPNextStruct(
                            VkPhysicalDevicePartitionedAccelerationStructureFeaturesNV::class.java
                        ),
                        "partitionedAccelerationStructure",
                    )
                )
            } else {
                System.out.println(
                    "PRISM_PTLAS_UNAVAILABLE reason=extension or physical feature absent"
                )
            }
        }
        if (requested.clustered) {
            val name =
                NVClusterAccelerationStructure.VK_NV_CLUSTER_ACCELERATION_STRUCTURE_EXTENSION_NAME
            val feature =
                VkPhysicalDeviceClusterAccelerationStructureFeaturesNV.calloc(s).`sType$Default`()
            if (physical.hasDeviceExtension(name)) {
                VK11.vkGetPhysicalDeviceFeatures2(
                    physical.vkPhysicalDevice(),
                    VkPhysicalDeviceFeatures2.calloc(s).`sType$Default`().pNext(feature.address()),
                )
            }
            if (feature.clusterAccelerationStructure()) {
                extensions.add(name)
                features.add(
                    VulkanFeature(
                        VulkanPNextStruct(
                            VkPhysicalDeviceClusterAccelerationStructureFeaturesNV::class.java
                        ),
                        "clusterAccelerationStructure",
                    )
                )
            } else {
                System.out.println(
                    "PRISM_CLAS_UNAVAILABLE reason=extension or physical feature absent"
                )
            }
        }
        if (RayVariants.opacity()) {
            enableOpacity(physical, s, extensions, features)
        }
        val physicalVariants =
            requested.supportedBy(
                extensions.contains(
                    NVClusterAccelerationStructure
                        .VK_NV_CLUSTER_ACCELERATION_STRUCTURE_EXTENSION_NAME
                ),
                extensions.contains(
                    NVPartitionedAccelerationStructure
                        .VK_NV_PARTITIONED_ACCELERATION_STRUCTURE_EXTENSION_NAME
                ),
            )
        return PathDispatch.selected()
            .enable(
                current.composite(FeatureSet("PrismBounce KHR ray query", extensions, features)),
                physical,
                physicalVariants,
            )
    }
}

private fun enableOpacity(
    physical: VulkanPhysicalDevice,
    s: MemoryStack,
    extensions: MutableSet<String>,
    features: MutableSet<VulkanFeature>,
) {
    val ext = java.util.Set.of("VK_EXT_opacity_micromap", "VK_KHR_synchronization2")
    if (physical.getMissingExtensions(ext).isEmpty()) {
        val feature = VkPhysicalDeviceOpacityMicromapFeaturesEXT.calloc(s).`sType$Default`()
        VK11.vkGetPhysicalDeviceFeatures2(
            physical.vkPhysicalDevice(),
            VkPhysicalDeviceFeatures2.calloc(s).`sType$Default`().pNext(feature.address()),
        )
        if (feature.micromap()) {
            extensions.addAll(ext)
            features.add(
                VulkanFeature(
                    VulkanPNextStruct(VkPhysicalDeviceOpacityMicromapFeaturesEXT::class.java),
                    "micromap",
                )
            )
            System.out.println("PRISM_RT_OPACITY_REQUEST api=EXT")
            return
        }
    }
    // RenderPearl requests Vulkan 1.2. Include the dependencies that
    // were subsequently promoted into Vulkan 1.3.
    val khr =
        java.util.Set.of(
            "VK_KHR_opacity_micromap",
            "VK_KHR_device_address_commands",
            "VK_KHR_synchronization2",
            "VK_EXT_extended_dynamic_state",
        )
    val missing = physical.getMissingExtensions(khr)
    val opacity = VkPhysicalDeviceOpacityMicromapFeaturesKHR.calloc(s).`sType$Default`()
    val commands =
        VkPhysicalDeviceDeviceAddressCommandsFeaturesKHR.calloc(s)
            .`sType$Default`()
            .pNext(opacity.address())
    if (missing.isEmpty()) {
        VK11.vkGetPhysicalDeviceFeatures2(
            physical.vkPhysicalDevice(),
            VkPhysicalDeviceFeatures2.calloc(s).`sType$Default`().pNext(commands.address()),
        )
    }
    if (!missing.isEmpty() || !opacity.micromap() || !commands.deviceAddressCommands()) {
        System.out.printf(
            "PRISM_RT_OPACITY_UNAVAILABLE extensions=%s feature=%b deviceAddressCommands=%b%n",
            missing,
            opacity.micromap(),
            commands.deviceAddressCommands(),
        )
        return
    }
    extensions.addAll(khr)
    features.add(
        VulkanFeature(
            VulkanPNextStruct(VkPhysicalDeviceOpacityMicromapFeaturesKHR::class.java),
            "micromap",
        )
    )
    features.add(
        VulkanFeature(
            VulkanPNextStruct(VkPhysicalDeviceDeviceAddressCommandsFeaturesKHR::class.java),
            "deviceAddressCommands",
        )
    )
    System.out.println("PRISM_RT_OPACITY_REQUEST api=KHR")
}
