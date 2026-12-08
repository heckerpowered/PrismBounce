package prism.primary;

import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import org.lwjgl.vulkan.VkDevice;

public final class SharcDeviceFeatures {
    private static final Set<Long> admitted=ConcurrentHashMap.newKeySet();
    private SharcDeviceFeatures() {}
    public static void admit(long physicalDevice) { admitted.add(physicalDevice); }
    static boolean enabled(VkDevice device) { return admitted.contains(device.getPhysicalDevice().address()); }
}
