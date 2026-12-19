package prism.primary

import org.lwjgl.system.MemoryStack
import org.lwjgl.system.MemoryUtil
import org.lwjgl.vulkan.*
import org.lwjgl.vulkan.KHRRayTracingPipeline.*
import org.lwjgl.vulkan.VK10.*
import org.lwjgl.vulkan.VK11.vkGetPhysicalDeviceProperties2
import org.lwjgl.vulkan.VK12.*

class RayGenDispatch : AutoCloseable {
    private val device: VkDevice
    private var pipeline: Long = 0L
    private var sbtBuffer: Long = 0L
    private var sbtMemory: Long = 0L
    private var sbtAddress: Long = 0L
    private var sbtStride: Long = 0L

    constructor(device: VkDevice, layout: Long, module: Long, width: Int, height: Int) {
        this.device = device
        val caps = device.getCapabilities()
        if (
            !caps.VK_KHR_ray_tracing_pipeline ||
                caps.vkCmdTraceRaysKHR == 0L ||
                caps.vkGetRayTracingShaderGroupHandlesKHR == 0L ||
                caps.vkCreateRayTracingPipelinesKHR == 0L
        )
            throw IllegalStateException("RayGen requested without enabled logical device pipeline")
        try {
            MemoryStack.stackPush().use { s ->
                val properties =
                    VkPhysicalDeviceRayTracingPipelinePropertiesKHR.calloc(s).`sType$Default`()
                vkGetPhysicalDeviceProperties2(
                    device.getPhysicalDevice(),
                    VkPhysicalDeviceProperties2.calloc(s)
                        .`sType$Default`()
                        .pNext(properties.address()),
                )
                val p = VkPhysicalDeviceProperties.calloc(s)
                vkGetPhysicalDeviceProperties(device.getPhysicalDevice(), p)
                val limits = p.limits()
                validateDispatchSize(
                    width,
                    height,
                    Integer.toUnsignedLong(properties.maxRayDispatchInvocationCount()),
                    (limits.maxComputeWorkGroupCount(0)).toLong() *
                        limits.maxComputeWorkGroupSize(0),
                    (limits.maxComputeWorkGroupCount(1)).toLong() *
                        limits.maxComputeWorkGroupSize(1),
                )
                val handleBytes = properties.shaderGroupHandleSize()
                val alignment = properties.shaderGroupBaseAlignment()
                sbtStride = align(handleBytes.toLong(), properties.shaderGroupHandleAlignment())
                if (
                    handleBytes <= 0 ||
                        alignment <= 0 ||
                        (alignment and (alignment - 1)) != 0 ||
                        sbtStride > properties.maxShaderGroupStride()
                )
                    throw IllegalStateException("RayGen shader binding table limits invalid")
                val stages = VkPipelineShaderStageCreateInfo.calloc(1, s)
                stages
                    .get(0)
                    .`sType$Default`()
                    .stage(VK_SHADER_STAGE_RAYGEN_BIT_KHR)
                    .module(module)
                    .pName(s.UTF8("main"))
                val groups = VkRayTracingShaderGroupCreateInfoKHR.calloc(1, s)
                groups
                    .get(0)
                    .`sType$Default`()
                    .type(VK_RAY_TRACING_SHADER_GROUP_TYPE_GENERAL_KHR)
                    .generalShader(0)
                    .anyHitShader(VK_SHADER_UNUSED_KHR)
                    .closestHitShader(VK_SHADER_UNUSED_KHR)
                    .intersectionShader(VK_SHADER_UNUSED_KHR)
                val info = VkRayTracingPipelineCreateInfoKHR.calloc(1, s)
                info
                    .get(0)
                    .`sType$Default`()
                    .layout(layout)
                    .pStages(stages)
                    .pGroups(groups)
                    .maxPipelineRayRecursionDepth(1)
                    .basePipelineIndex(-1)
                val out = s.callocLong(1)
                val result = vkCreateRayTracingPipelinesKHR(device, 0L, 0L, info, null, out)
                pipeline = out.get(0)
                PrimaryCompute.check(result, "ray generation pipeline")
                val handle = s.malloc(handleBytes)
                PrimaryCompute.check(
                    vkGetRayTracingShaderGroupHandlesKHR(device, pipeline, 0, 1, handle),
                    "RayGen shader group handle",
                )
                val bytes = Math.addExact(sbtStride, alignment - 1L)
                PrimaryCompute.check(
                    vkCreateBuffer(
                        device,
                        VkBufferCreateInfo.calloc(s)
                            .`sType$Default`()
                            .size(bytes)
                            .usage(
                                VK_BUFFER_USAGE_SHADER_BINDING_TABLE_BIT_KHR or
                                    VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT
                            )
                            .sharingMode(VK_SHARING_MODE_EXCLUSIVE),
                        null,
                        out,
                    ),
                    "RayGen shader binding table buffer",
                )
                sbtBuffer = out.get(0)
                val requirements = VkMemoryRequirements.calloc(s)
                vkGetBufferMemoryRequirements(device, sbtBuffer, requirements)
                val mem = VkPhysicalDeviceMemoryProperties.calloc(s)
                vkGetPhysicalDeviceMemoryProperties(device.getPhysicalDevice(), mem)
                var selected = -1
                val wanted =
                    VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT or VK_MEMORY_PROPERTY_HOST_COHERENT_BIT
                for (i in 0 until mem.memoryTypeCount()) {
                    if (
                        ((requirements.memoryTypeBits() ushr i) and 1) != 0 &&
                            (mem.memoryTypes(i).propertyFlags() and wanted) == wanted
                    ) {
                        selected = i
                        break
                    }
                }
                if (selected < 0)
                    throw IllegalStateException(
                        "Host-coherent memory unavailable for tiny RayGen shader binding table"
                    )
                val flags =
                    VkMemoryAllocateFlagsInfo.calloc(s)
                        .`sType$Default`()
                        .flags(VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT)
                PrimaryCompute.check(
                    vkAllocateMemory(
                        device,
                        VkMemoryAllocateInfo.calloc(s)
                            .`sType$Default`()
                            .pNext(flags.address())
                            .allocationSize(requirements.size())
                            .memoryTypeIndex(selected),
                        null,
                        out,
                    ),
                    "RayGen shader binding memory",
                )
                sbtMemory = out.get(0)
                PrimaryCompute.check(
                    vkBindBufferMemory(device, sbtBuffer, sbtMemory, 0L),
                    "RayGen shader binding table memory bind",
                )
                val address =
                    vkGetBufferDeviceAddress(
                        device,
                        VkBufferDeviceAddressInfo.calloc(s).`sType$Default`().buffer(sbtBuffer),
                    )
                if (address == 0L)
                    throw IllegalStateException("RayGen shader binding table has no device address")
                val offset = (-address) and (alignment - 1L)
                sbtAddress = address + offset
                if (offset + sbtStride > bytes)
                    throw IllegalStateException("RayGen shader binding table alignment")
                val mapped = s.mallocPointer(1)
                PrimaryCompute.check(
                    vkMapMemory(device, sbtMemory, 0L, bytes, 0, mapped),
                    "RayGen shader binding table map",
                )
                try {
                    MemoryUtil.memByteBuffer(mapped.get(0) + offset, handleBytes).put(handle)
                } finally {
                    vkUnmapMemory(device, sbtMemory)
                }
            }
        } catch (failure: Throwable) {
            if (failure !is RuntimeException && failure !is Error) throw failure
            close()
            throw failure
        }
    }

    fun pipeline(): Long = pipeline

    fun record(cmd: VkCommandBuffer, s: MemoryStack, width: Int, height: Int) {
        val raygen =
            VkStridedDeviceAddressRegionKHR.calloc(s)
                .deviceAddress(sbtAddress)
                .stride(sbtStride)
                .size(sbtStride)
        val empty = VkStridedDeviceAddressRegionKHR.calloc(s)
        vkCmdTraceRaysKHR(cmd, raygen, empty, empty, empty, width, height, 1)
    }

    override fun close() {
        if (pipeline != 0L) {
            vkDestroyPipeline(device, pipeline, null)
            pipeline = 0L
        }
        if (sbtBuffer != 0L) {
            vkDestroyBuffer(device, sbtBuffer, null)
            sbtBuffer = 0L
        }
        if (sbtMemory != 0L) {
            vkFreeMemory(device, sbtMemory, null)
            sbtMemory = 0L
        }
    }

    companion object {
        @JvmStatic
        fun validateDispatchSize(
            width: Int,
            height: Int,
            maxInvocations: Long,
            maxWidth: Long,
            maxHeight: Long,
        ) {
            if (width <= 0 || height <= 0 || width.toLong() * height > maxInvocations)
                throw IllegalArgumentException("RayGen dispatch exceeds device invocation limit")
            if (width > maxWidth || height > maxHeight)
                throw IllegalArgumentException("RayGen dispatch exceeds device axis limit")
        }

        @JvmStatic
        fun align(length: Long, alignment: Int): Long {
            if (alignment <= 0 || (alignment and (alignment - 1)) != 0)
                throw IllegalArgumentException("Alignment must be a positive power of two")
            return Math.addExact(length, alignment - 1L) and -(alignment.toLong())
        }
    }
}
