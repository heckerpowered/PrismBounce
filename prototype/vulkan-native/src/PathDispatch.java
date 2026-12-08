package prism.primary;

import java.util.Set;
import com.mojang.renderpearl.backend.vulkan.VulkanPhysicalDevice;
import com.mojang.renderpearl.backend.vulkan.init.FeatureSet;
import com.mojang.renderpearl.backend.vulkan.init.VulkanFeature;
import com.mojang.renderpearl.backend.vulkan.init.VulkanPNextStruct;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.vulkan.*;
import static org.lwjgl.vulkan.VK11.*;
import static org.lwjgl.vulkan.KHRRayTracingPipeline.*;
import static org.lwjgl.vulkan.EXTRayTracingInvocationReorder.*;

public enum PathDispatch {
    Compute, Ser;

    public static PathDispatch selected() {
        return switch(System.getProperty("prism.rt.dispatch","ser")){
            case "compute" -> Compute;
            case "ser" -> Ser;
            default -> throw new IllegalArgumentException("prism.rt.dispatch must be compute or ser");
        };
    }

    public boolean isRayGen(){return this!=Compute;}

    static PathDispatch resolved(boolean hardware,boolean logicalSer,RayVariants active){
        if(selected()==Compute)return Compute;
        String failure=!hardware?"active backend has no hardware ray query":
            active.usesAlternateAcceleration()?"SER is not certified with alternate acceleration structures":
            !logicalSer?"required Vulkan logical-device features were not enabled":null;
        if(failure==null)return Ser;
        System.out.printf("PRISM_SER_FALLBACK dispatch=compute reason=%s%n",failure);
        return Compute;
    }

    static boolean eligibleForSer(boolean hardware,RayVariants active){
        return hardware&&!active.usesAlternateAcceleration();
    }

    public FeatureSet enable(FeatureSet current,VulkanPhysicalDevice physical,RayVariants active){
        if(!isRayGen()||!eligibleForSer(true,active))return current;
        var extensions=Set.of(VK_KHR_RAY_TRACING_PIPELINE_EXTENSION_NAME,VK_EXT_RAY_TRACING_INVOCATION_REORDER_EXTENSION_NAME);
        var missing=physical.getMissingExtensions(extensions);
        if(!missing.isEmpty()){
            System.out.printf("PRISM_SER_UNAVAILABLE extensions=%s%n",missing);
            return current;
        }
        try(var s=MemoryStack.stackPush()){
            var invocationReorder=VkPhysicalDeviceRayTracingInvocationReorderFeaturesEXT.calloc(s).sType$Default();
            var pipeline=VkPhysicalDeviceRayTracingPipelineFeaturesKHR.calloc(s).sType$Default().pNext(invocationReorder.address());
            vkGetPhysicalDeviceFeatures2(physical.vkPhysicalDevice(),
                VkPhysicalDeviceFeatures2.calloc(s).sType$Default().pNext(pipeline.address()));
            var reorder=VkPhysicalDeviceRayTracingInvocationReorderPropertiesEXT.calloc(s).sType$Default();
            vkGetPhysicalDeviceProperties2(physical.vkPhysicalDevice(),
                VkPhysicalDeviceProperties2.calloc(s).sType$Default().pNext(reorder.address()));
            if(!pipeline.rayTracingPipeline()||!invocationReorder.rayTracingInvocationReorder()
                    ||reorder.rayTracingInvocationReorderReorderingHint()!=VK_RAY_TRACING_INVOCATION_REORDER_MODE_REORDER_EXT){
                System.out.println("PRISM_SER_UNAVAILABLE reason=RayGen or hardware reordering feature absent");
                return current;
            }
            var rtFeature=new VulkanFeature(new VulkanPNextStruct(VkPhysicalDeviceRayTracingPipelineFeaturesKHR.class),"rayTracingPipeline");
            var serFeature=new VulkanFeature(new VulkanPNextStruct(VkPhysicalDeviceRayTracingInvocationReorderFeaturesEXT.class),"rayTracingInvocationReorder");
            return current.composite(new FeatureSet("PrismBounce shader execution reordering",extensions,Set.of(rtFeature,serFeature)));
        }
    }

    int swizzleWidth(boolean hardware){
        int requested=WorkgroupSwizzle.requestedWidth();
        return hardware&&!isRayGen()?requested:0;
    }

    String shaderSource(String source,boolean hardware,boolean contacts,boolean clustered) {
        if(isRayGen()&&!hardware)throw new IllegalStateException("SER requires hardware KHR ray query");
        String version=hardware?"#version 460\n#define PRISM_HARDWARE_RAYS 1":"#version 450";
        if(contacts)version+="\n#define PRISM_CONTACTS 1";
        if(clustered)version+="\n#define PRISM_CLUSTERS 1";
        version+=WorkgroupSwizzle.shaderDefine(swizzleWidth(hardware));
        if(isRayGen())version+="\n#extension GL_EXT_ray_tracing : require";
        if(this==Ser)version+="\n#extension GL_EXT_shader_invocation_reorder : require";
        source=replaceUnique(source,"#version 450",version);
        if(isRayGen()){
            source=replaceUnique(source,"layout(local_size_x=8, local_size_y=8) in;","");
            source=replaceUnique(source,"gl_GlobalInvocationID.xy","gl_LaunchIDEXT.xy");
        }
        if(this==Ser){
            // Hit selection and alpha tests are already complete; do not change candidate order or RNG.
            String anchor="vec3 albedo=h.surface.albedo*.86;";
            source=replaceUnique(source,anchor,"reorderThreadEXT(hash(h.id)&31u, 5u);\n        "+anchor);
        }
        return source;
    }

    private static String replaceUnique(String source,String anchor,String replacement){
        int p=source.indexOf(anchor);
        if(p<0 || source.indexOf(anchor,p+anchor.length())>=0)
            throw new IllegalStateException("Path shader specialization anchor is absent or ambiguous: "+anchor);
        return source.substring(0,p)+replacement+source.substring(p+anchor.length());
    }
}
