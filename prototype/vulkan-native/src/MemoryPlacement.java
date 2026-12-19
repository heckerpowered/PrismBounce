package prism.primary;

import org.lwjgl.system.MemoryStack;
import org.lwjgl.vulkan.*;
import static org.lwjgl.vulkan.VK10.*;

/** Chooses a compatible allocation. The buffer or image owner frees the returned memory. */
enum MemoryPlacement {
    DEVICE, HOST, MAPPED_SCENE;

    long allocate(VkDevice device, MemoryStack stack, VkMemoryRequirements req, VkMemoryAllocateInfo info, String operation) {
        var memory = VkPhysicalDeviceMemoryProperties.malloc(stack);
        vkGetPhysicalDeviceMemoryProperties(device.getPhysicalDevice(), memory);
        int required = this == DEVICE ? VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT
            : VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        var out = stack.mallocLong(1);
        info.allocationSize(req.size());

        // Scene tables are mapped once but read by every ray. Prefer CPU-visible VRAM,
        // retaining ordinary coherent memory on devices with a small or absent BAR.
        int fallback = -1;
        int localResult = VK_SUCCESS;
        for (int i = 0; i < memory.memoryTypeCount(); i++) {
            int flags = memory.memoryTypes(i).propertyFlags();
            if ((req.memoryTypeBits() & (1 << i)) == 0 || (flags & required) != required) continue;
            if (this == MAPPED_SCENE && (flags & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) == 0) {
                if (fallback < 0) fallback = i;
                continue;
            }
            int result = vkAllocateMemory(device, info.memoryTypeIndex(i), null, out);
            if (this == MAPPED_SCENE && result == VK_ERROR_OUT_OF_DEVICE_MEMORY) {
                localResult = result;
                continue;
            }
            PrimaryCompute.check(result, operation);
            return out.get(0);
        }
        if (fallback < 0) {
            PrimaryCompute.check(localResult, operation);
            throw new IllegalStateException(operation + ": no compatible memory type");
        }
        PrimaryCompute.check(vkAllocateMemory(device, info.memoryTypeIndex(fallback), null, out), operation);
        return out.get(0);
    }
}
