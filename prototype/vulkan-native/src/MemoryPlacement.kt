package prism.primary

import org.lwjgl.system.MemoryStack
import org.lwjgl.vulkan.*
import org.lwjgl.vulkan.VK10.*

/** Chooses a compatible allocation. The buffer or image owner frees the returned memory. */
enum class MemoryPlacement {
    DEVICE,
    HOST,
    MAPPED_SCENE;

    fun allocate(
        device: VkDevice,
        stack: MemoryStack,
        req: VkMemoryRequirements,
        info: VkMemoryAllocateInfo,
        operation: String,
    ): Long {
        val memory = VkPhysicalDeviceMemoryProperties.malloc(stack)
        vkGetPhysicalDeviceMemoryProperties(device.getPhysicalDevice(), memory)
        val required =
            (if (this == DEVICE) VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT
            else (VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT or VK_MEMORY_PROPERTY_HOST_COHERENT_BIT))
        val out = stack.mallocLong(1)
        info.allocationSize(req.size())
        // Scene tables are mapped once but read by every ray. Prefer CPU-visible VRAM,
        // retaining ordinary coherent memory on devices with a small or absent BAR.
        var fallback = -1
        var localResult = VK_SUCCESS
        for (i in 0 until memory.memoryTypeCount()) {
            val flags = memory.memoryTypes(i).propertyFlags()
            if ((req.memoryTypeBits() and (1 shl i)) == 0 || (flags and required) != required)
                continue
            if (this == MAPPED_SCENE && (flags and VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) == 0) {
                if (fallback < 0) {
                    fallback = i
                }
                continue
            }
            val result = vkAllocateMemory(device, info.memoryTypeIndex(i), null, out)
            if (this == MAPPED_SCENE && result == VK_ERROR_OUT_OF_DEVICE_MEMORY) {
                localResult = result
                continue
            }
            PrimaryCompute.check(result, operation)
            return out.get(0)
        }
        if (fallback < 0) {
            PrimaryCompute.check(localResult, operation)
            throw IllegalStateException(operation + ": no compatible memory type")
        }
        PrimaryCompute.check(
            vkAllocateMemory(device, info.memoryTypeIndex(fallback), null, out),
            operation,
        )
        return out.get(0)
    }
}
