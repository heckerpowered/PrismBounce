package prism.primary

import com.mojang.renderpearl.backend.vulkan.VulkanCommandEncoder
import com.mojang.renderpearl.backend.vulkan.VulkanDevice
import com.mojang.renderpearl.backend.vulkan.VulkanQueue
import java.util.ArrayDeque
import org.lwjgl.system.MemoryStack
import org.lwjgl.vulkan.*
import org.lwjgl.vulkan.KHRSynchronization2.vkQueueSubmit2KHR
import org.lwjgl.vulkan.VK10.*
import org.lwjgl.vulkan.VK12.*
import org.lwjgl.vulkan.VK13.*

class AsyncRrTimeline : AutoCloseable {
    private val device: VkDevice
    private val compute: VulkanQueue
    private val graphicsFamily: Int
    private val pool: Long
    private val ready: Long
    private val consumed: Long
    private val order: AsyncRrPlan = AsyncRrPlan()
    private val inFlight: ArrayDeque<Submission> = ArrayDeque<AsyncRrTimeline.Submission>()

    @JvmRecord private data class Submission(val frame: Long, val command: VkCommandBuffer)

    constructor(renderDevice: VulkanDevice) {
        device = renderDevice.vkDevice()
        compute = renderDevice.computeQueue()
        graphicsFamily = renderDevice.graphicsQueue().queueFamilyIndex()
        var madePool = 0L
        var madeReady = 0L
        var madeConsumed = 0L
        try {
            MemoryStack.stackPush().use { s ->
                val ptr = s.mallocLong(1)
                val info =
                    VkCommandPoolCreateInfo.calloc(s)
                        .`sType$Default`()
                        .flags(VK_COMMAND_POOL_CREATE_TRANSIENT_BIT)
                        .queueFamilyIndex(compute.queueFamilyIndex())
                PrimaryCompute.check(
                    vkCreateCommandPool(device, info, null, ptr),
                    "async RR command pool",
                )
                madePool = ptr.get(0)
                madeReady = semaphore(s)
                madeConsumed = semaphore(s)
            }
        } catch (e: Throwable) {
            if (e !is RuntimeException && e !is Error) throw e
            dispose(madePool, madeReady, madeConsumed)
            throw e
        }
        pool = madePool
        ready = madeReady
        consumed = madeConsumed
    }

    private fun semaphore(s: MemoryStack): Long {
        val out = s.mallocLong(1)
        val type =
            VkSemaphoreTypeCreateInfo.calloc(s)
                .`sType$Default`()
                .semaphoreType(VK_SEMAPHORE_TYPE_TIMELINE)
                .initialValue(0L)
        val info = VkSemaphoreCreateInfo.calloc(s).`sType$Default`().pNext(type.address())
        PrimaryCompute.check(vkCreateSemaphore(device, info, null, out), "async RR timeline")
        return out.get(0)
    }

    fun imageFamilies(): IntArray {
        val c = compute.queueFamilyIndex()
        return if (c == graphicsFamily) IntArray(0) else intArrayOf(graphicsFamily, c)
    }

    fun nextFrame(): Long = order.next()

    fun begin(): VkCommandBuffer {
        MemoryStack.stackPush().use { s ->
            val completed = s.mallocLong(1)
            PrimaryCompute.check(
                vkGetSemaphoreCounterValue(device, ready, completed),
                "poll async RR timeline",
            )
            while (inFlight.isNotEmpty() && inFlight.peekFirst().frame <= completed.get(0)) {
                vkFreeCommandBuffers(device, pool, inFlight.removeFirst().command)
            }
            val pointer = s.mallocPointer(1)
            val allocate =
                VkCommandBufferAllocateInfo.calloc(s)
                    .`sType$Default`()
                    .commandPool(pool)
                    .commandBufferCount(1)
                    .level(VK_COMMAND_BUFFER_LEVEL_PRIMARY)
            PrimaryCompute.check(
                vkAllocateCommandBuffers(device, allocate, pointer),
                "allocate async RR prefix",
            )
            val command = VkCommandBuffer(pointer.get(0), device)
            val begin =
                VkCommandBufferBeginInfo.calloc(s)
                    .`sType$Default`()
                    .flags(VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT)
            PrimaryCompute.check(vkBeginCommandBuffer(command, begin), "begin async RR prefix")
            return command
        }
    }

    /**
     * Submit the compute prefix before registering the graphics wait. A successful submission owns
     * the command buffer until the ready timeline reaches [frame].
     */
    fun enqueue(graphics: VulkanCommandEncoder, prefix: VkCommandBuffer, frame: Long) {
        val previous = order.reuseAfter(frame)
        PrimaryCompute.check(vkEndCommandBuffer(prefix), "end async RR prefix")
        MemoryStack.stackPush().use { s ->
            val commands = VkCommandBufferSubmitInfo.calloc(1, s)
            commands.get(0).`sType$Default`().commandBuffer(prefix)
            val signal = VkSemaphoreSubmitInfo.calloc(1, s)
            signal
                .get(0)
                .`sType$Default`()
                .semaphore(ready)
                .value(frame)
                .stageMask(VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT)
            val submit = VkSubmitInfo2.calloc(1, s)
            submit
                .get(0)
                .`sType$Default`()
                .pCommandBufferInfos(commands)
                .pSignalSemaphoreInfos(signal)
            if (previous != 0L) {
                val wait = VkSemaphoreSubmitInfo.calloc(1, s)
                wait
                    .get(0)
                    .`sType$Default`()
                    .semaphore(consumed)
                    .value(previous)
                    .stageMask(VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT)
                submit.get(0).pWaitSemaphoreInfos(wait)
            }
            PrimaryCompute.check(
                vkQueueSubmit2KHR(compute.vkQueue(), submit, VK_NULL_HANDLE),
                "submit async RR prefix",
            )
        }
        inFlight.addLast(Submission(frame, prefix))
        order.enqueued(frame)
        graphics.waitSemaphore(ready, frame, VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT)
    }

    /** Schedule the consumed signal on graphics. GPU completion can occur later. */
    fun retire(graphics: VulkanCommandEncoder): Boolean {
        val frame = order.pending()
        if (frame == 0L) return false
        graphics.signalSemaphore(consumed, frame, VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT)
        order.retire(frame)
        return true
    }

    private fun dispose(p: Long, r: Long, c: Long) {
        if (c != 0L) {
            vkDestroySemaphore(device, c, null)
        }
        if (r != 0L) {
            vkDestroySemaphore(device, r, null)
        }
        if (p != 0L) {
            vkDestroyCommandPool(device, p, null)
        }
    }

    // Owner has flushed the graphics encoder and drained the VkDevice before close.
    override fun close() {
        dispose(pool, ready, consumed)
    }

    companion object {
        @JvmStatic
        fun unavailable(renderDevice: VulkanDevice): String? {
            val gfx = renderDevice.graphicsQueue()
            val compute: VulkanQueue? = renderDevice.computeQueue()
            if (compute == null || compute.vkQueue().address() == gfx.vkQueue().address())
                return "no independent compute queue"
            val device = renderDevice.vkDevice()
            if (
                device.getCapabilities().vkQueueSubmit2KHR == 0L ||
                    device.getCapabilities().vkGetSemaphoreCounterValue == 0L
            )
                return "timeline semaphores or synchronization2 unavailable"
            MemoryStack.stackPush().use { s ->
                val n = s.ints(0)
                vkGetPhysicalDeviceQueueFamilyProperties(device.getPhysicalDevice(), n, null)
                val families = VkQueueFamilyProperties.calloc(n.get(0), s)
                vkGetPhysicalDeviceQueueFamilyProperties(device.getPhysicalDevice(), n, families)
                if (
                    (families.get(compute.queueFamilyIndex()).queueFlags() and
                        VK_QUEUE_COMPUTE_BIT) == 0
                )
                    return "independent queue does not support compute"
            }
            return null
        }
    }
}
