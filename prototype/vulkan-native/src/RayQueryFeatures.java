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
import prism.primary.NativeRayData;
import static org.lwjgl.vulkan.KHRAccelerationStructure.*;
import static org.lwjgl.vulkan.KHRRayQuery.*;
import static org.lwjgl.vulkan.KHRDeferredHostOperations.*;

@Mixin(VulkanBackend.class)
abstract class RayQueryFeatures {
    @ModifyVariable(method="createDevice(Lcom/mojang/renderpearl/backend/vulkan/init/FeatureSet;Lcom/mojang/renderpearl/backend/vulkan/VulkanPhysicalDevice;)Lorg/lwjgl/vulkan/VkDevice;",
        at=@At("HEAD"),argsOnly=true,ordinal=0,require=1)
    private static FeatureSet prism$enableRayQuery(FeatureSet current,FeatureSet original,VulkanPhysicalDevice physical){
        if(System.getProperty("prism.native.scene")==null || NativeRayData.mode()==NativeRayData.Mode.Software)return current;
        Set<String> extensions=Set.of(VK_KHR_ACCELERATION_STRUCTURE_EXTENSION_NAME,
            VK_KHR_RAY_QUERY_EXTENSION_NAME,VK_KHR_DEFERRED_HOST_OPERATIONS_EXTENSION_NAME);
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
            return current.composite(new FeatureSet("PrismBounce KHR ray query",extensions,Set.of(
                new VulkanFeature(VulkanFeatureSets.VK12_FEATURES_STRUCT,"bufferDeviceAddress"),
                new VulkanFeature(new VulkanPNextStruct(VkPhysicalDeviceAccelerationStructureFeaturesKHR.class),"accelerationStructure"),
                new VulkanFeature(new VulkanPNextStruct(VkPhysicalDeviceRayQueryFeaturesKHR.class),"rayQuery")
            )));
        }
    }
}
