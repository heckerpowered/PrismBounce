package prism.primary.mixin;

import java.util.Set;
import java.util.HashSet;
import com.mojang.renderpearl.backend.vulkan.VulkanBackend;
import com.mojang.renderpearl.backend.vulkan.VulkanFeatureSets;
import com.mojang.renderpearl.backend.vulkan.VulkanPhysicalDevice;
import com.mojang.renderpearl.backend.vulkan.init.*;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.vulkan.*;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.*;
import prism.primary.NativeRayData;
import prism.primary.RayVariants;
import prism.primary.PathDispatch;
import static org.lwjgl.vulkan.KHRAccelerationStructure.*;
import static org.lwjgl.vulkan.KHRRayQuery.*;
import static org.lwjgl.vulkan.KHRDeferredHostOperations.*;

@Mixin(VulkanBackend.class)
abstract class RayQueryFeatures {
    @ModifyVariable(method="createDevice(Lcom/mojang/renderpearl/backend/vulkan/init/FeatureSet;Lcom/mojang/renderpearl/backend/vulkan/VulkanPhysicalDevice;)Lorg/lwjgl/vulkan/VkDevice;",
        at=@At("HEAD"),argsOnly=true,ordinal=0,require=1)
    private static FeatureSet prism$enableRayQuery(FeatureSet current,FeatureSet original,VulkanPhysicalDevice physical){
        if(System.getProperty("prism.native.scene")==null)return current;
        var requested=RayVariants.requested();
        if(NativeRayData.mode()==NativeRayData.Mode.Software)return current;
        Set<String> extensions=new HashSet<>(Set.of(VK_KHR_ACCELERATION_STRUCTURE_EXTENSION_NAME,
            VK_KHR_RAY_QUERY_EXTENSION_NAME,VK_KHR_DEFERRED_HOST_OPERATIONS_EXTENSION_NAME));
        Set<String> missing=physical.getMissingExtensions(extensions);
        if(!missing.isEmpty()){
            System.out.printf("PRISM_NATIVE_RAYS_UNAVAILABLE extensions=%s%n",missing);
            return current;
        }
        try(var s=MemoryStack.stackPush()){
            var ray=VkPhysicalDeviceRayQueryFeaturesKHR.calloc(s).sType$Default();
            var as=VkPhysicalDeviceAccelerationStructureFeaturesKHR.calloc(s).sType$Default().pNext(ray.address());
            var vk12=VkPhysicalDeviceVulkan12Features.calloc(s).sType$Default().pNext(as.address());
            VK11.vkGetPhysicalDeviceFeatures2(physical.vkPhysicalDevice(),
                VkPhysicalDeviceFeatures2.calloc(s).sType$Default().pNext(vk12.address()));
            if(!ray.rayQuery() || !as.accelerationStructure() || !vk12.bufferDeviceAddress()){
                System.out.println("PRISM_NATIVE_RAYS_UNAVAILABLE missing required feature bits");
                return current;
            }
            var features=new HashSet<>(Set.of(
                new VulkanFeature(VulkanFeatureSets.VK12_FEATURES_STRUCT,"bufferDeviceAddress"),
                new VulkanFeature(new VulkanPNextStruct(VkPhysicalDeviceAccelerationStructureFeaturesKHR.class),"accelerationStructure"),
                new VulkanFeature(new VulkanPNextStruct(VkPhysicalDeviceRayQueryFeaturesKHR.class),"rayQuery")
            ));
            if(requested.partitioned()){
                String name=NVPartitionedAccelerationStructure.VK_NV_PARTITIONED_ACCELERATION_STRUCTURE_EXTENSION_NAME;
                var feature=VkPhysicalDevicePartitionedAccelerationStructureFeaturesNV.calloc(s).sType$Default();
                if(physical.hasDeviceExtension(name))VK11.vkGetPhysicalDeviceFeatures2(physical.vkPhysicalDevice(),
                    VkPhysicalDeviceFeatures2.calloc(s).sType$Default().pNext(feature.address()));
                if(feature.partitionedAccelerationStructure()){
                    extensions.add(name);
                    features.add(new VulkanFeature(new VulkanPNextStruct(VkPhysicalDevicePartitionedAccelerationStructureFeaturesNV.class),
                        "partitionedAccelerationStructure"));
                }else System.out.println("PRISM_PTLAS_UNAVAILABLE reason=extension or physical feature absent");
            }
            if(requested.clustered()){
                String name=NVClusterAccelerationStructure.VK_NV_CLUSTER_ACCELERATION_STRUCTURE_EXTENSION_NAME;
                var feature=VkPhysicalDeviceClusterAccelerationStructureFeaturesNV.calloc(s).sType$Default();
                if(physical.hasDeviceExtension(name))VK11.vkGetPhysicalDeviceFeatures2(physical.vkPhysicalDevice(),
                    VkPhysicalDeviceFeatures2.calloc(s).sType$Default().pNext(feature.address()));
                if(feature.clusterAccelerationStructure()){
                    extensions.add(name);
                    features.add(new VulkanFeature(new VulkanPNextStruct(VkPhysicalDeviceClusterAccelerationStructureFeaturesNV.class),
                        "clusterAccelerationStructure"));
                }else System.out.println("PRISM_CLAS_UNAVAILABLE reason=extension or physical feature absent");
            }
            if(RayVariants.opacity()){
                // RenderPearl requests Vulkan 1.2 at instance creation. Include the Vulkan 1.2
                // path dependencies for KHR_device_address_commands, not just the promoted 1.3 API.
                Set<String> needed=Set.of("VK_KHR_opacity_micromap","VK_KHR_device_address_commands",
                    "VK_KHR_synchronization2","VK_EXT_extended_dynamic_state");
                Set<String> opacityMissing=physical.getMissingExtensions(needed);
                var opacity=VkPhysicalDeviceOpacityMicromapFeaturesKHR.calloc(s).sType$Default();
                var addressCommands=VkPhysicalDeviceDeviceAddressCommandsFeaturesKHR.calloc(s).sType$Default().pNext(opacity.address());
                if(opacityMissing.isEmpty())VK11.vkGetPhysicalDeviceFeatures2(physical.vkPhysicalDevice(),
                    VkPhysicalDeviceFeatures2.calloc(s).sType$Default().pNext(addressCommands.address()));
                if(!opacityMissing.isEmpty() || !opacity.micromap() || !addressCommands.deviceAddressCommands()){
                    System.out.printf("PRISM_RT_OPACITY_UNAVAILABLE extensions=%s feature=%b deviceAddressCommands=%b%n",
                         opacityMissing,opacity.micromap(),addressCommands.deviceAddressCommands());
                }else{
                    extensions.addAll(needed);
                    features.add(new VulkanFeature(new VulkanPNextStruct(VkPhysicalDeviceOpacityMicromapFeaturesKHR.class),"micromap"));
                    features.add(new VulkanFeature(new VulkanPNextStruct(VkPhysicalDeviceDeviceAddressCommandsFeaturesKHR.class),"deviceAddressCommands"));
                    System.out.println("PRISM_RT_OPACITY_REQUEST");
                }
            }
            var physicalVariants=requested.supportedBy(
                extensions.contains(NVClusterAccelerationStructure.VK_NV_CLUSTER_ACCELERATION_STRUCTURE_EXTENSION_NAME),
                extensions.contains(NVPartitionedAccelerationStructure.VK_NV_PARTITIONED_ACCELERATION_STRUCTURE_EXTENSION_NAME));
            return PathDispatch.selected().enable(current.composite(new FeatureSet("PrismBounce KHR ray query",extensions,features)),physical,physicalVariants);
        }
    }
}
