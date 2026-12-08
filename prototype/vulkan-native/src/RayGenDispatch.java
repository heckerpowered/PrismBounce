package prism.primary;

import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import org.lwjgl.vulkan.*;
import static org.lwjgl.vulkan.VK10.*;
import static org.lwjgl.vulkan.VK11.vkGetPhysicalDeviceProperties2;
import static org.lwjgl.vulkan.VK12.*;
import static org.lwjgl.vulkan.KHRRayTracingPipeline.*;

final class RayGenDispatch implements AutoCloseable {
    private final VkDevice device;
    private long pipeline,sbtBuffer,sbtMemory,sbtAddress,sbtStride;

    RayGenDispatch(VkDevice device,long layout,long module,int width,int height){
        this.device=device;
        var caps=device.getCapabilities();
        if(!caps.VK_KHR_ray_tracing_pipeline||caps.vkCmdTraceRaysKHR==0
                || caps.vkGetRayTracingShaderGroupHandlesKHR==0 || caps.vkCreateRayTracingPipelinesKHR==0)
            throw new IllegalStateException("RayGen requested without enabled logical device pipeline");
        try(var s=MemoryStack.stackPush()){
            var properties=VkPhysicalDeviceRayTracingPipelinePropertiesKHR.calloc(s).sType$Default();
            vkGetPhysicalDeviceProperties2(device.getPhysicalDevice(),
                VkPhysicalDeviceProperties2.calloc(s).sType$Default().pNext(properties.address()));
            var p=VkPhysicalDeviceProperties.calloc(s);
            vkGetPhysicalDeviceProperties(device.getPhysicalDevice(),p);
            var limits=p.limits();
            validateDispatchSize(width,height,Integer.toUnsignedLong(properties.maxRayDispatchInvocationCount()),
                (long)limits.maxComputeWorkGroupCount(0)*limits.maxComputeWorkGroupSize(0),
                (long)limits.maxComputeWorkGroupCount(1)*limits.maxComputeWorkGroupSize(1));
            int handleBytes=properties.shaderGroupHandleSize(), alignment=properties.shaderGroupBaseAlignment();
            sbtStride=align(handleBytes,properties.shaderGroupHandleAlignment());
            if(handleBytes<=0||alignment<=0||(alignment&(alignment-1))!=0||sbtStride>properties.maxShaderGroupStride())
                throw new IllegalStateException("RayGen shader binding table limits invalid");
            var stages=VkPipelineShaderStageCreateInfo.calloc(1,s);
            stages.get(0).sType$Default().stage(VK_SHADER_STAGE_RAYGEN_BIT_KHR).module(module).pName(s.UTF8("main"));
            var groups=VkRayTracingShaderGroupCreateInfoKHR.calloc(1,s);
            groups.get(0).sType$Default().type(VK_RAY_TRACING_SHADER_GROUP_TYPE_GENERAL_KHR)
                .generalShader(0).anyHitShader(VK_SHADER_UNUSED_KHR).closestHitShader(VK_SHADER_UNUSED_KHR)
                .intersectionShader(VK_SHADER_UNUSED_KHR);
            var info=VkRayTracingPipelineCreateInfoKHR.calloc(1,s);
            info.get(0).sType$Default().layout(layout).pStages(stages).pGroups(groups)
                .maxPipelineRayRecursionDepth(1).basePipelineIndex(-1);
            var out=s.callocLong(1);
            int result=vkCreateRayTracingPipelinesKHR(device,0,0,info,null,out);
            pipeline=out.get(0);
            PrimaryCompute.check(result,"ray generation pipeline");
            var handle=s.malloc(handleBytes);
            PrimaryCompute.check(vkGetRayTracingShaderGroupHandlesKHR(device,pipeline,0,1,handle),"RayGen shader group handle");
            long bytes=Math.addExact(sbtStride,alignment-1L);
            PrimaryCompute.check(vkCreateBuffer(device,VkBufferCreateInfo.calloc(s).sType$Default().size(bytes)
                .usage(VK_BUFFER_USAGE_SHADER_BINDING_TABLE_BIT_KHR|VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT)
                .sharingMode(VK_SHARING_MODE_EXCLUSIVE),null,out),"RayGen shader binding table buffer");
            sbtBuffer=out.get(0);
            var requirements=VkMemoryRequirements.calloc(s);
            vkGetBufferMemoryRequirements(device,sbtBuffer,requirements);
            var mem=VkPhysicalDeviceMemoryProperties.calloc(s);
            vkGetPhysicalDeviceMemoryProperties(device.getPhysicalDevice(),mem);
            int selected=-1,wanted=VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT|VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
            for(int i=0;i<mem.memoryTypeCount();i++)
                if(((requirements.memoryTypeBits()>>>i)&1)!=0 && (mem.memoryTypes(i).propertyFlags()&wanted)==wanted){
                    selected=i;break;
                }
            if(selected<0)throw new IllegalStateException("Host-coherent memory unavailable for tiny RayGen shader binding table");
            var flags=VkMemoryAllocateFlagsInfo.calloc(s).sType$Default().flags(VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT);
            PrimaryCompute.check(vkAllocateMemory(device,VkMemoryAllocateInfo.calloc(s).sType$Default()
                .pNext(flags.address()).allocationSize(requirements.size()).memoryTypeIndex(selected),null,out),"RayGen shader binding memory");
            sbtMemory=out.get(0);
            PrimaryCompute.check(vkBindBufferMemory(device,sbtBuffer,sbtMemory,0),"RayGen shader binding table memory bind");
            long address=vkGetBufferDeviceAddress(device,VkBufferDeviceAddressInfo.calloc(s).sType$Default().buffer(sbtBuffer));
            if(address==0)throw new IllegalStateException("RayGen shader binding table has no device address");
            long offset=(-address)&(alignment-1L);
            sbtAddress=address+offset;
            if(offset+sbtStride>bytes)throw new IllegalStateException("RayGen shader binding table alignment");
            var mapped=s.mallocPointer(1);
            PrimaryCompute.check(vkMapMemory(device,sbtMemory,0,bytes,0,mapped),"RayGen shader binding table map");
            try {MemoryUtil.memByteBuffer(mapped.get(0)+offset,handleBytes).put(handle);}
            finally {vkUnmapMemory(device,sbtMemory);}
        }catch(RuntimeException|Error failure){
            close();
            throw failure;
        }
    }

    static void validateDispatchSize(int width,int height,long maxInvocations,long maxWidth,long maxHeight){
        if(width<=0 || height<=0 || (long)width*height>maxInvocations)
            throw new IllegalArgumentException("RayGen dispatch exceeds device invocation limit");
        if(width>maxWidth || height>maxHeight)
            throw new IllegalArgumentException("RayGen dispatch exceeds device axis limit");
    }

    static long align(long length,int alignment){
        if(alignment<=0 || (alignment&(alignment-1))!=0)throw new IllegalArgumentException("Alignment must be a positive power of two");
        return Math.addExact(length,alignment-1L)&-((long)alignment);
    }

    long pipeline(){return pipeline;}

    void record(VkCommandBuffer cmd,MemoryStack s,int width,int height){
        var raygen=VkStridedDeviceAddressRegionKHR.calloc(s).deviceAddress(sbtAddress).stride(sbtStride).size(sbtStride);
        var empty=VkStridedDeviceAddressRegionKHR.calloc(s);
        vkCmdTraceRaysKHR(cmd,raygen,empty,empty,empty,width,height,1);
    }

    @Override public void close(){
        if(pipeline!=0){vkDestroyPipeline(device,pipeline,null);pipeline=0;}
        if(sbtBuffer!=0){vkDestroyBuffer(device,sbtBuffer,null);sbtBuffer=0;}
        if(sbtMemory!=0){vkFreeMemory(device,sbtMemory,null);sbtMemory=0;}
    }
}
