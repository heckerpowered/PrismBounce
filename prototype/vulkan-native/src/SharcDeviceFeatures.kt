package prism.primary

import java.util.concurrent.ConcurrentHashMap
import org.lwjgl.vulkan.VkDevice

object SharcDeviceFeatures {
    private val admitted: MutableSet<Long> = ConcurrentHashMap.newKeySet()

    @JvmStatic
    fun admit(physicalDevice: Long) {
        admitted.add(physicalDevice)
    }

    @JvmStatic
    fun enabled(device: VkDevice): Boolean = admitted.contains(device.getPhysicalDevice().address())
}
