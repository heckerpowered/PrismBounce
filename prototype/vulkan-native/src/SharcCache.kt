package prism.primary

import java.nio.*
import java.util.*
import org.lwjgl.system.MemoryStack
import org.lwjgl.system.MemoryUtil
import org.lwjgl.vulkan.*
import org.lwjgl.vulkan.VK10.*
import org.lwjgl.vulkan.VK12.*

class SharcCache : AutoCloseable {
    @JvmRecord
    private data class Buffer(val id: Long, val mem: Long, val address: Long, val bytes: Long)

    private val device: VkDevice
    private val keys: Buffer
    private val accum: Buffer
    private val resolved: Buffer
    private val addresses: Buffer
    private val update: Long
    private val resolve: Long
    private val buffers: ArrayList<Buffer> = ArrayList<SharcCache.Buffer>()

    fun interface Compiler {
        fun compile(source: String, name: String): Long
    }

    private var frame: Int = 0

    constructor(device: VkDevice, source: SharcSources.Programs, compiler: Compiler) {
        this.device = device
        try {
            MemoryStack.stackPush().use { s ->
                keys = allocate(s, SLOTS * 8L, true, false)
                accum = allocate(s, SLOTS * 16L, true, false)
                resolved = allocate(s, SLOTS * 16L, true, false)
                addresses = allocate(s, 32L, false, true)
                val pointer = s.mallocPointer(1)
                PrimaryCompute.check(
                    vkMapMemory(device, addresses.mem, 0L, addresses.bytes, 0, pointer),
                    "SHaRC address map",
                )
                MemoryUtil.memByteBuffer(pointer.get(0), 32)
                    .putLong(keys.address)
                    .putLong(accum.address)
                    .putLong(resolved.address)
                    .putInt(SLOTS)
                    .putInt(0)
                vkUnmapMemory(device, addresses.mem)
                update = compiler.compile(source.update, "sharc-update.comp")
                resolve = compiler.compile(source.resolve, "sharc-resolve.comp")
                System.out.printf(
                    "PRISM_SHARC_INIT slots=%d cacheBytes=%d%n",
                    SLOTS,
                    keys.bytes + accum.bytes + resolved.bytes,
                )
            }
        } catch (failure: Throwable) {
            if (failure !is RuntimeException && failure !is Error) throw failure
            destroy()
            throw failure
        }
    }

    private fun allocate(s: MemoryStack, bytes: Long, bda: Boolean, host: Boolean): Buffer {
        val out = s.mallocLong(1)
        val flags =
            (VK_BUFFER_USAGE_STORAGE_BUFFER_BIT or VK_BUFFER_USAGE_TRANSFER_DST_BIT) or
                (if (bda) VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT else 0)
        PrimaryCompute.check(
            vkCreateBuffer(
                device,
                VkBufferCreateInfo.calloc(s)
                    .`sType$Default`()
                    .size(bytes)
                    .usage(flags)
                    .sharingMode(VK_SHARING_MODE_EXCLUSIVE),
                null,
                out,
            ),
            "SHaRC buffer",
        )
        val id = out.get(0)
        var mem = 0L
        try {
            val req = VkMemoryRequirements.calloc(s)
            vkGetBufferMemoryRequirements(device, id, req)
            val props = VkPhysicalDeviceMemoryProperties.calloc(s)
            vkGetPhysicalDeviceMemoryProperties(device.getPhysicalDevice(), props)
            val mask =
                if (host)
                    (VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT or VK_MEMORY_PROPERTY_HOST_COHERENT_BIT)
                else VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT
            var i = 0
            while (
                i < props.memoryTypeCount() &&
                    (((req.memoryTypeBits() ushr i) and 1) == 0 ||
                        (props.memoryTypes(i).propertyFlags() and mask) != mask)
            ) {
                i++
            }
            if (i == props.memoryTypeCount()) throw IllegalStateException("SHaRC no memory type")
            val ai =
                VkMemoryAllocateInfo.calloc(s)
                    .`sType$Default`()
                    .allocationSize(req.size())
                    .memoryTypeIndex(i)
            if (bda) {
                ai.pNext(
                    VkMemoryAllocateFlagsInfo.calloc(s)
                        .`sType$Default`()
                        .flags(VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT)
                        .address()
                )
            }
            PrimaryCompute.check(vkAllocateMemory(device, ai, null, out), "SHaRC memory")
            mem = out.get(0)
            PrimaryCompute.check(vkBindBufferMemory(device, id, mem, 0L), "SHaRC buffer bind")
            val address =
                if (bda)
                    vkGetBufferDeviceAddress(
                        device,
                        VkBufferDeviceAddressInfo.calloc(s).`sType$Default`().buffer(id),
                    )
                else 0L
            if (bda && address == 0L) throw IllegalStateException("SHaRC BDA returned zero")
            val buffer = Buffer(id, mem, address, bytes)
            buffers.add(buffer)
            return buffer
        } catch (failure: Throwable) {
            if (failure !is RuntimeException && failure !is Error) throw failure
            vkDestroyBuffer(device, id, null)
            if (mem != 0L) {
                vkFreeMemory(device, mem, null)
            }
            throw failure
        }
    }

    fun writeAddressDescriptor(s: MemoryStack, write: VkWriteDescriptorSet, set: Long) {
        val info = VkDescriptorBufferInfo.calloc(1, s)
        info.get(0).buffer(addresses.id).offset(0L).range(addresses.bytes)
        write
            .`sType$Default`()
            .dstSet(set)
            .dstBinding(SharcSources.ADDRESS_BINDING)
            .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
            .descriptorCount(1)
            .pBufferInfo(info)
    }

    fun record(
        cmd: VkCommandBuffer,
        width: Int,
        height: Int,
        resetReason: String?,
        consumers: Int,
    ) {
        if (resetReason != null) {
            memory(
                cmd,
                VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                VK_PIPELINE_STAGE_TRANSFER_BIT,
                VK_ACCESS_MEMORY_READ_BIT or VK_ACCESS_MEMORY_WRITE_BIT,
                VK_ACCESS_TRANSFER_WRITE_BIT,
            )
            for (buf in java.util.List.of(keys, accum, resolved)) {
                vkCmdFillBuffer(cmd, buf.id, 0L, buf.bytes, 0)
            }
            System.out.printf("PRISM_SHARC_RESET frame=%d reason=%s%n", frame + 1, resetReason)
        }
        memory(
            cmd,
            VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
            VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
            VK_ACCESS_SHADER_WRITE_BIT or VK_ACCESS_TRANSFER_WRITE_BIT,
            VK_ACCESS_SHADER_READ_BIT or VK_ACCESS_SHADER_WRITE_BIT,
        )
        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, update)
        vkCmdDispatch(cmd, (width + 39) / 40, (height + 39) / 40, 1)
        memory(
            cmd,
            VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
            VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
            VK_ACCESS_SHADER_WRITE_BIT,
            VK_ACCESS_SHADER_READ_BIT or VK_ACCESS_SHADER_WRITE_BIT,
        )
        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, resolve)
        vkCmdDispatch(cmd, 128, SLOTS / (128 * 64), 1)
        memory(
            cmd,
            VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
            consumers,
            VK_ACCESS_SHADER_WRITE_BIT,
            VK_ACCESS_SHADER_READ_BIT or VK_ACCESS_SHADER_WRITE_BIT,
        )
        frame++
    }

    override fun close() {
        destroy()
    }

    private fun destroy() {
        for (buffer in buffers) {
            vkDestroyBuffer(device, buffer.id, null)
            vkFreeMemory(device, buffer.mem, null)
        }
        buffers.clear()
    }

    companion object {
        private val SLOTS: Int =
            1 shl Math.clamp(Integer.getInteger("prism.sharc.log2", 18).toLong(), 16, 23)

        private fun memory(cmd: VkCommandBuffer, src: Int, dst: Int, sAccess: Int, dAccess: Int) {
            MemoryStack.stackPush().use { s ->
                val v = VkMemoryBarrier.calloc(1, s)
                v.get(0).`sType$Default`().srcAccessMask(sAccess).dstAccessMask(dAccess)
                vkCmdPipelineBarrier(cmd, src, dst, 0, v, null, null)
            }
        }
    }
}
