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
    Compute, RayGen, Ser;

    public static PathDispatch selected() {
        return switch(System.getProperty("prism.rt.dispatch","compute")){
            case "compute" -> Compute;
            case "raygen" -> RayGen;
            case "ser" -> Ser;
            default -> throw new IllegalArgumentException("prism.rt.dispatch must be compute, raygen or ser");
        };
    }

    public boolean isRayGen(){return this!=Compute;}

    public void checkVariant(){
        if(!isRayGen())return;
        if(NativeRayData.mode()==NativeRayData.Mode.Software
                || RayVariants.experimental() || Boolean.getBoolean("prism.sharc")
                || !System.getProperty("prism.native.asSchedule","off").equalsIgnoreCase("off"))
            throw new IllegalArgumentException("RayGen/SER QA requires plain KHR ray query, without SHaRC, optional AS variants, or async AS scheduling");
    }

    public FeatureSet enable(FeatureSet current,VulkanPhysicalDevice physical){
        if(!isRayGen())return current;
        checkVariant();
        var extensions=this==Ser
            ? Set.of(VK_KHR_RAY_TRACING_PIPELINE_EXTENSION_NAME,VK_EXT_RAY_TRACING_INVOCATION_REORDER_EXTENSION_NAME)
            : Set.of(VK_KHR_RAY_TRACING_PIPELINE_EXTENSION_NAME);
        var missing=physical.getMissingExtensions(extensions);
        if(!missing.isEmpty())throw new IllegalStateException("RayGen/SER QA missing device extensions "+missing);
        try(var s=MemoryStack.stackPush()){
            var pipeline=VkPhysicalDeviceRayTracingPipelineFeaturesKHR.calloc(s).sType$Default();
            var invocationReorder=VkPhysicalDeviceRayTracingInvocationReorderFeaturesEXT.calloc(s).sType$Default();
            if(this==Ser)pipeline.pNext(invocationReorder.address());
            vkGetPhysicalDeviceFeatures2(physical.vkPhysicalDevice(),
                VkPhysicalDeviceFeatures2.calloc(s).sType$Default().pNext(pipeline.address()));
            if(!pipeline.rayTracingPipeline())throw new IllegalStateException("RayGen node unavailable: rayTracingPipeline=false");
            var rtFeature=new VulkanFeature(new VulkanPNextStruct(VkPhysicalDeviceRayTracingPipelineFeaturesKHR.class),"rayTracingPipeline");
            if(this!=Ser)return current.composite(new FeatureSet("PrismBounce RayGen control",extensions,Set.of(rtFeature)));
            var reorder=VkPhysicalDeviceRayTracingInvocationReorderPropertiesEXT.calloc(s).sType$Default();
            vkGetPhysicalDeviceProperties2(physical.vkPhysicalDevice(),
                VkPhysicalDeviceProperties2.calloc(s).sType$Default().pNext(reorder.address()));
            if(!invocationReorder.rayTracingInvocationReorder()
                    || reorder.rayTracingInvocationReorderReorderingHint()!=VK_RAY_TRACING_INVOCATION_REORDER_MODE_REORDER_EXT)
                throw new IllegalStateException("SER QA requires feature and a hardware reorder hint");
            var serFeature=new VulkanFeature(new VulkanPNextStruct(VkPhysicalDeviceRayTracingInvocationReorderFeaturesEXT.class),"rayTracingInvocationReorder");
            return current.composite(new FeatureSet("PrismBounce RayGen + SER",extensions,Set.of(rtFeature,serFeature)));
        }
    }

    String shaderSource(String source,boolean hardware,boolean contacts) {
        if(isRayGen()&&!hardware)throw new IllegalStateException("RayGen/SER QA requires hardware KHR ray query");
        String version=hardware?"#version 460\n#define PRISM_HARDWARE_RAYS 1":"#version 450";
        if(contacts)version+="\n#define PRISM_CONTACTS 1";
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
