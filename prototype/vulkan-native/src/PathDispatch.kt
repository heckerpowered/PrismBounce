package prism.primary

import com.mojang.renderpearl.backend.vulkan.VulkanPhysicalDevice
import com.mojang.renderpearl.backend.vulkan.init.FeatureSet
import com.mojang.renderpearl.backend.vulkan.init.VulkanFeature
import com.mojang.renderpearl.backend.vulkan.init.VulkanPNextStruct
import org.lwjgl.system.MemoryStack
import org.lwjgl.vulkan.*
import org.lwjgl.vulkan.EXTRayTracingInvocationReorder.*
import org.lwjgl.vulkan.KHRRayTracingPipeline.*
import org.lwjgl.vulkan.VK11.*

enum class PathDispatch {
    Compute,
    Ser;

    fun isRayGen(): Boolean = this != Compute

    fun enable(
        current: FeatureSet,
        physical: VulkanPhysicalDevice,
        active: RayVariants,
    ): FeatureSet {
        if (!isRayGen() || !eligibleForSer(true, active)) return current
        val extensions =
            java.util.Set.of(
                VK_KHR_RAY_TRACING_PIPELINE_EXTENSION_NAME,
                VK_EXT_RAY_TRACING_INVOCATION_REORDER_EXTENSION_NAME,
            )
        val missing = physical.getMissingExtensions(extensions)
        if (!missing.isEmpty()) {
            System.out.printf("PRISM_SER_UNAVAILABLE extensions=%s%n", missing)
            return current
        }
        MemoryStack.stackPush().use { s ->
            val invocationReorder =
                VkPhysicalDeviceRayTracingInvocationReorderFeaturesEXT.calloc(s).`sType$Default`()
            val pipeline =
                VkPhysicalDeviceRayTracingPipelineFeaturesKHR.calloc(s)
                    .`sType$Default`()
                    .pNext(invocationReorder.address())
            vkGetPhysicalDeviceFeatures2(
                physical.vkPhysicalDevice(),
                VkPhysicalDeviceFeatures2.calloc(s).`sType$Default`().pNext(pipeline.address()),
            )
            val reorder =
                VkPhysicalDeviceRayTracingInvocationReorderPropertiesEXT.calloc(s).`sType$Default`()
            vkGetPhysicalDeviceProperties2(
                physical.vkPhysicalDevice(),
                VkPhysicalDeviceProperties2.calloc(s).`sType$Default`().pNext(reorder.address()),
            )
            if (
                !pipeline.rayTracingPipeline() ||
                    !invocationReorder.rayTracingInvocationReorder() ||
                    reorder.rayTracingInvocationReorderReorderingHint() !=
                        VK_RAY_TRACING_INVOCATION_REORDER_MODE_REORDER_EXT
            ) {
                System.out.println(
                    "PRISM_SER_UNAVAILABLE reason=RayGen or hardware reordering feature absent"
                )
                return current
            }
            val rtFeature =
                VulkanFeature(
                    VulkanPNextStruct(VkPhysicalDeviceRayTracingPipelineFeaturesKHR::class.java),
                    "rayTracingPipeline",
                )
            val serFeature =
                VulkanFeature(
                    VulkanPNextStruct(
                        VkPhysicalDeviceRayTracingInvocationReorderFeaturesEXT::class.java
                    ),
                    "rayTracingInvocationReorder",
                )
            return current.composite(
                FeatureSet(
                    "PrismBounce shader execution reordering",
                    extensions,
                    java.util.Set.of(rtFeature, serFeature),
                )
            )
        }
    }

    fun swizzleWidth(hardware: Boolean): Int {
        val requested = WorkgroupSwizzle.requestedWidth()
        return if (hardware && !isRayGen()) requested else 0
    }

    fun shaderSource(
        source: String,
        hardware: Boolean,
        contacts: Boolean,
        clustered: Boolean,
    ): String {
        var source = source
        if (isRayGen() && !hardware)
            throw IllegalStateException("SER requires hardware KHR ray query")
        var version =
            if (hardware) "#version 460\n#define PRISM_HARDWARE_RAYS 1" else "#version 450"
        if (contacts) {
            version += "\n#define PRISM_CONTACTS 1"
        }
        if (clustered) {
            version += "\n#define PRISM_CLUSTERS 1"
        }
        version += WorkgroupSwizzle.shaderDefine(swizzleWidth(hardware))
        if (isRayGen()) {
            version += "\n#extension GL_EXT_ray_tracing : require"
        }
        if (this == Ser) {
            version += "\n#extension GL_EXT_shader_invocation_reorder : require"
        }
        if (isRayGen()) {
            version += "\n#define PRISM_SER 1"
        }
        source = TransportSettings.expand(source)
        source =
            replaceUnique(source, "#version 450", version + "\n" + TransportSettings.definitions())
        return source
    }

    companion object {
        @JvmStatic
        fun selected(): PathDispatch {
            return when (System.getProperty("prism.rt.dispatch", "ser")) {
                "compute" -> Compute
                "ser" -> Ser
                else -> throw IllegalArgumentException("prism.rt.dispatch must be compute or ser")
            }
        }

        @JvmStatic
        fun resolved(hardware: Boolean, logicalSer: Boolean, active: RayVariants): PathDispatch {
            if (selected() == Compute) return Compute
            val failure =
                when {
                    !hardware -> "active backend has no hardware ray query"
                    active.usesAlternateAcceleration() ->
                        "SER is not certified with alternate acceleration structures"
                    !logicalSer -> "required Vulkan logical-device features were not enabled"
                    else -> return Ser
                }
            System.out.printf("PRISM_SER_FALLBACK dispatch=compute reason=%s%n", failure)
            return Compute
        }

        @JvmStatic
        fun eligibleForSer(hardware: Boolean, active: RayVariants): Boolean =
            hardware && !active.usesAlternateAcceleration()

        private fun replaceUnique(source: String, anchor: String, replacement: String): String {
            val p = source.indexOf(anchor)
            if (p < 0 || source.indexOf(anchor, p + anchor.length) >= 0)
                throw IllegalStateException(
                    "Path shader specialization anchor is absent or ambiguous: " + anchor
                )
            return source.substring(0, p) + replacement + source.substring(p + anchor.length)
        }
    }
}
