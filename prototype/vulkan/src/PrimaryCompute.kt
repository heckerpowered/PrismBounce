package prism.primary

import java.nio.*
import org.joml.Vector3fc
import org.lwjgl.system.MemoryStack
import org.lwjgl.system.MemoryUtil
import org.lwjgl.util.shaderc.Shaderc.*
import org.lwjgl.vulkan.*
import org.lwjgl.vulkan.VK10.*

class PrimaryCompute : AutoCloseable {
    private val device: VkDevice
    private val width: Int
    private val height: Int
    private val image: Long
    private val imageMemory: Long
    private val view: Long
    private val voxels: Long
    private val voxelMemory: Long
    private val layout: Long
    private val pipelineLayout: Long
    private val pipeline: Long
    private val pool: Long
    private val set: Long
    private val probe: Long
    private val probeMemory: Long
    private var first: Boolean = true
    private val history: Long
    private val historyMemory: Long
    private val denoise: Long

    @JvmRecord
    private data class Guide(
        val image: Long,
        val memory: Long,
        val view: Long,
        val format: Int,
        val bytesPerPixel: Int,
    )

    private val guide: Array<Guide?> = arrayOfNulls<PrimaryCompute.Guide>(6)
    private val guideRead: Long
    private val guideReadMemory: Long
    private val guideFrameBytes: Int

    @Throws(Exception::class)
    constructor(device: VkDevice, width: Int, height: Int, map: IntArray) {
        this.device = device
        this.width = width
        this.height = height
        MemoryStack.stackPush().use { s ->
            val out = s.mallocLong(1)
            val img =
                VkImageCreateInfo.calloc(s)
                    .`sType$Default`()
                    .imageType(VK_IMAGE_TYPE_2D)
                    .format(VK_FORMAT_R8G8B8A8_UNORM)
                    .mipLevels(1)
                    .arrayLayers(1)
                    .samples(VK_SAMPLE_COUNT_1_BIT)
                    .tiling(VK_IMAGE_TILING_OPTIMAL)
                    .usage(VK_IMAGE_USAGE_STORAGE_BIT or VK_IMAGE_USAGE_TRANSFER_SRC_BIT)
                    .sharingMode(VK_SHARING_MODE_EXCLUSIVE)
                    .initialLayout(VK_IMAGE_LAYOUT_UNDEFINED)
            img.extent().set(width, height, 1)
            check(vkCreateImage(device, img, null, out), "image")
            image = out.get(0)
            val req = VkMemoryRequirements.calloc(s)
            vkGetImageMemoryRequirements(device, image, req)
            imageMemory = allocate(s, req, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT)
            check(vkBindImageMemory(device, image, imageMemory, 0L), "image memory bind")
            val iv =
                VkImageViewCreateInfo.calloc(s)
                    .`sType$Default`()
                    .image(image)
                    .viewType(VK_IMAGE_VIEW_TYPE_2D)
                    .format(VK_FORMAT_R8G8B8A8_UNORM)
            iv.subresourceRange().set(VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1)
            check(vkCreateImageView(device, iv, null, out), "output image view")
            view = out.get(0)
            guide[0] = newGuide(s, VK_FORMAT_R16G16B16A16_SFLOAT, 8)
            guide[1] = newGuide(s, VK_FORMAT_R16G16B16A16_SFLOAT, 8)
            guide[2] = newGuide(s, VK_FORMAT_R16G16B16A16_SFLOAT, 8)
            guide[3] = newGuide(s, VK_FORMAT_R16G16B16A16_SFLOAT, 8)
            guide[4] = newGuide(s, VK_FORMAT_R32_SFLOAT, 4)
            guide[5] = newGuide(s, VK_FORMAT_R16G16_SFLOAT, 4)
            guideFrameBytes = 40 * Math.multiplyExact(width, height)
            check(
                vkCreateBuffer(
                    device,
                    VkBufferCreateInfo.calloc(s)
                        .`sType$Default`()
                        .size(16L * guideFrameBytes + 8L * width * height * 4)
                        .usage(VK_BUFFER_USAGE_TRANSFER_DST_BIT)
                        .sharingMode(VK_SHARING_MODE_EXCLUSIVE),
                    null,
                    out,
                ),
                "guide readback",
            )
            guideRead = out.get(0)
            vkGetBufferMemoryRequirements(device, guideRead, req)
            guideReadMemory =
                allocate(
                    s,
                    req,
                    VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT or VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
                )
            check(vkBindBufferMemory(device, guideRead, guideReadMemory, 0L), "guide readback bind")
            val bytes = map.size * 4L
            check(
                vkCreateBuffer(
                    device,
                    VkBufferCreateInfo.calloc(s)
                        .`sType$Default`()
                        .size(bytes)
                        .usage(VK_BUFFER_USAGE_STORAGE_BUFFER_BIT)
                        .sharingMode(VK_SHARING_MODE_EXCLUSIVE),
                    null,
                    out,
                ),
                "terrain buffer",
            )
            voxels = out.get(0)
            vkGetBufferMemoryRequirements(device, voxels, req)
            voxelMemory =
                allocate(
                    s,
                    req,
                    VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT or VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
                )
            check(vkBindBufferMemory(device, voxels, voxelMemory, 0L), "terrain bind")
            val address = s.mallocPointer(1)
            check(vkMapMemory(device, voxelMemory, 0L, bytes, 0, address), "terrain map")
            MemoryUtil.memIntBuffer(address.get(0), map.size).put(map)
            vkUnmapMemory(device, voxelMemory)
            check(
                vkCreateBuffer(
                    device,
                    VkBufferCreateInfo.calloc(s)
                        .`sType$Default`()
                        .size(PROBE_BYTES.toLong())
                        .usage(VK_BUFFER_USAGE_STORAGE_BUFFER_BIT)
                        .sharingMode(VK_SHARING_MODE_EXCLUSIVE),
                    null,
                    out,
                ),
                "probe buffer",
            )
            probe = out.get(0)
            vkGetBufferMemoryRequirements(device, probe, req)
            probeMemory =
                allocate(
                    s,
                    req,
                    VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT or VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
                )
            check(vkBindBufferMemory(device, probe, probeMemory, 0L), "probe bind")
            val historyBytes = 64L * width * height
            check(
                vkCreateBuffer(
                    device,
                    VkBufferCreateInfo.calloc(s)
                        .`sType$Default`()
                        .size(historyBytes)
                        .usage(VK_BUFFER_USAGE_STORAGE_BUFFER_BIT)
                        .sharingMode(VK_SHARING_MODE_EXCLUSIVE),
                    null,
                    out,
                ),
                "history buffer",
            )
            history = out.get(0)
            vkGetBufferMemoryRequirements(device, history, req)
            historyMemory = allocate(s, req, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT)
            check(vkBindBufferMemory(device, history, historyMemory, 0L), "history bind")
            val bindings = VkDescriptorSetLayoutBinding.calloc(10, s)
            bindings
                .get(9)
                .binding(9)
                .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
                .descriptorCount(1)
                .stageFlags(VK_SHADER_STAGE_COMPUTE_BIT)
            bindings
                .get(0)
                .binding(0)
                .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE)
                .descriptorCount(1)
                .stageFlags(VK_SHADER_STAGE_COMPUTE_BIT)
            bindings
                .get(1)
                .binding(1)
                .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
                .descriptorCount(1)
                .stageFlags(VK_SHADER_STAGE_COMPUTE_BIT)
            bindings
                .get(2)
                .binding(2)
                .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
                .descriptorCount(1)
                .stageFlags(VK_SHADER_STAGE_COMPUTE_BIT)
            for (i in 0 until guide.size) {
                bindings
                    .get(i + 3)
                    .binding(i + 3)
                    .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE)
                    .descriptorCount(1)
                    .stageFlags(VK_SHADER_STAGE_COMPUTE_BIT)
            }
            check(
                vkCreateDescriptorSetLayout(
                    device,
                    VkDescriptorSetLayoutCreateInfo.calloc(s).`sType$Default`().pBindings(bindings),
                    null,
                    out,
                ),
                "descriptor layout",
            )
            layout = out.get(0)
            val push = VkPushConstantRange.calloc(1, s)
            push.get(0).stageFlags(VK_SHADER_STAGE_COMPUTE_BIT).offset(0).size(116)
            check(
                vkCreatePipelineLayout(
                    device,
                    VkPipelineLayoutCreateInfo.calloc(s)
                        .`sType$Default`()
                        .pSetLayouts(s.longs(layout))
                        .pPushConstantRanges(push),
                    null,
                    out,
                ),
                "pipeline layout",
            )
            pipelineLayout = out.get(0)
            pipeline = compile(s, "prism-primary.comp")
            denoise = if (CONVENTIONAL) compile(s, "prism-denoise.comp") else 0L
            val sizes = VkDescriptorPoolSize.calloc(2, s)
            sizes.get(0).type(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(7)
            sizes.get(1).type(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(3)
            check(
                vkCreateDescriptorPool(
                    device,
                    VkDescriptorPoolCreateInfo.calloc(s)
                        .`sType$Default`()
                        .maxSets(1)
                        .pPoolSizes(sizes),
                    null,
                    out,
                ),
                "descriptor pool",
            )
            pool = out.get(0)
            check(
                vkAllocateDescriptorSets(
                    device,
                    VkDescriptorSetAllocateInfo.calloc(s)
                        .`sType$Default`()
                        .descriptorPool(pool)
                        .pSetLayouts(s.longs(layout)),
                    out,
                ),
                "descriptor set",
            )
            set = out.get(0)
            val texture = VkDescriptorImageInfo.calloc(1, s)
            texture.get(0).imageView(view).imageLayout(VK_IMAGE_LAYOUT_GENERAL)
            val buffer = VkDescriptorBufferInfo.calloc(1, s)
            buffer.get(0).buffer(voxels).offset(0L).range(bytes)
            val probeInfo = VkDescriptorBufferInfo.calloc(1, s)
            probeInfo.get(0).buffer(probe).offset(0L).range(PROBE_BYTES.toLong())
            val writes = VkWriteDescriptorSet.calloc(10, s)
            val historyInfo = VkDescriptorBufferInfo.calloc(1, s)
            historyInfo.get(0).buffer(history).offset(0L).range(historyBytes)
            writes
                .get(9)
                .`sType$Default`()
                .dstSet(set)
                .dstBinding(9)
                .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
                .descriptorCount(1)
                .pBufferInfo(historyInfo)
            writes
                .get(0)
                .`sType$Default`()
                .dstSet(set)
                .dstBinding(0)
                .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE)
                .descriptorCount(1)
                .pImageInfo(texture)
            writes
                .get(1)
                .`sType$Default`()
                .dstSet(set)
                .dstBinding(1)
                .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
                .descriptorCount(1)
                .pBufferInfo(buffer)
            writes
                .get(2)
                .`sType$Default`()
                .dstSet(set)
                .dstBinding(2)
                .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
                .descriptorCount(1)
                .pBufferInfo(probeInfo)
            for (i in 0 until guide.size) {
                val g = VkDescriptorImageInfo.calloc(1, s)
                g.get(0).imageView(guide[i]!!.view).imageLayout(VK_IMAGE_LAYOUT_GENERAL)
                writes
                    .get(i + 3)
                    .`sType$Default`()
                    .dstSet(set)
                    .dstBinding(i + 3)
                    .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE)
                    .descriptorCount(1)
                    .pImageInfo(g)
            }
            vkUpdateDescriptorSets(device, writes, null)
        }
    }

    private fun newGuide(s: MemoryStack, format: Int, stride: Int): Guide {
        val out = s.mallocLong(1)
        val info =
            VkImageCreateInfo.calloc(s)
                .`sType$Default`()
                .imageType(VK_IMAGE_TYPE_2D)
                .format(format)
                .mipLevels(1)
                .arrayLayers(1)
                .samples(VK_SAMPLE_COUNT_1_BIT)
                .tiling(VK_IMAGE_TILING_OPTIMAL)
                .usage(
                    (VK_IMAGE_USAGE_STORAGE_BIT or VK_IMAGE_USAGE_TRANSFER_SRC_BIT) or
                        VK_IMAGE_USAGE_SAMPLED_BIT
                )
                .sharingMode(VK_SHARING_MODE_EXCLUSIVE)
                .initialLayout(VK_IMAGE_LAYOUT_UNDEFINED)
        info.extent().set(width, height, 1)
        check(vkCreateImage(device, info, null, out), "guide image")
        val imageHandle = out.get(0)
        val req = VkMemoryRequirements.calloc(s)
        vkGetImageMemoryRequirements(device, imageHandle, req)
        val memory = allocate(s, req, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT)
        check(vkBindImageMemory(device, imageHandle, memory, 0L), "guide image bind")
        val viewInfo =
            VkImageViewCreateInfo.calloc(s)
                .`sType$Default`()
                .image(imageHandle)
                .viewType(VK_IMAGE_VIEW_TYPE_2D)
                .format(format)
        viewInfo.subresourceRange().set(VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1)
        check(vkCreateImageView(device, viewInfo, null, out), "guide image view")
        return Guide(imageHandle, memory, out.get(0), format, stride)
    }

    private fun allocate(s: MemoryStack, req: VkMemoryRequirements, properties: Int): Long {
        val memory = VkPhysicalDeviceMemoryProperties.calloc(s)
        vkGetPhysicalDeviceMemoryProperties(device.getPhysicalDevice(), memory)
        for (i in 0 until memory.memoryTypeCount()) {
            if (
                ((req.memoryTypeBits() ushr i) and 1) == 0 ||
                    (memory.memoryTypes(i).propertyFlags() and properties) != properties
            )
                continue
            val out = s.mallocLong(1)
            check(
                vkAllocateMemory(
                    device,
                    VkMemoryAllocateInfo.calloc(s)
                        .`sType$Default`()
                        .allocationSize(req.size())
                        .memoryTypeIndex(i),
                    null,
                    out,
                ),
                "allocate",
            )
            return out.get(0)
        }
        throw IllegalStateException("No Vulkan memory type")
    }

    @Throws(Exception::class)
    private fun compile(s: MemoryStack, sourceName: String): Long {
        var source: String
        PrimaryCompute::class.java.getResourceAsStream("/" + sourceName).use { `in` ->
            if (`in` == null) throw IllegalStateException("Missing path tracing kernel")
            source = String(`in`.readAllBytes(), java.nio.charset.StandardCharsets.UTF_8)
        }
        val out = s.mallocLong(1)
        val compiler = shaderc_compiler_initialize()
        if (compiler == 0L) throw IllegalStateException("No shaderc")
        var result = 0L
        try {
            result =
                shaderc_compile_into_spv(
                    compiler,
                    source,
                    shaderc_compute_shader,
                    sourceName,
                    "main",
                    0L,
                )
            if (
                result == 0L ||
                    shaderc_result_get_compilation_status(result) !=
                        shaderc_compilation_status_success
            )
                throw IllegalStateException(
                    if (result == 0L) "No shader result"
                    else shaderc_result_get_error_message(result)
                )
            check(
                vkCreateShaderModule(
                    device,
                    VkShaderModuleCreateInfo.calloc(s)
                        .`sType$Default`()
                        .pCode(shaderc_result_get_bytes(result)!!),
                    null,
                    out,
                ),
                "shader module",
            )
            val module = out.get(0)
            try {
                val pipes = VkComputePipelineCreateInfo.calloc(1, s)
                pipes
                    .get(0)
                    .`sType$Default`()
                    .layout(pipelineLayout)
                    .basePipelineIndex(-1)
                    .stage()
                    .`sType$Default`()
                    .stage(VK_SHADER_STAGE_COMPUTE_BIT)
                    .module(module)
                    .pName(s.UTF8("main"))
                check(
                    vkCreateComputePipelines(device, 0L, pipes, null, out),
                    "path compute pipeline",
                )
                return out.get(0)
            } finally {
                vkDestroyShaderModule(device, module, null)
            }
        } finally {
            if (result != 0L) {
                shaderc_result_release(result)
            }
            shaderc_compiler_release(compiler)
        }
    }

    fun record(
        cmd: VkCommandBuffer,
        destination: Long,
        x: Float,
        y: Float,
        z: Float,
        halfFov: Float,
        forward: Vector3fc,
        right: Vector3fc,
        up: Vector3fc,
        px: Float,
        py: Float,
        pz: Float,
        prevFov: Float,
        prevForward: Vector3fc?,
        index: Int,
        near: Float,
        far: Float,
        cloudBase: Float,
        drift: Float,
        seed: Int,
        samples: Int,
    ) {
        MemoryStack.stackPush().use { s ->
            val start = VkImageMemoryBarrier.calloc(1 + guide.size, s)
            for (i in 0..guide.size) {
                start
                    .get(i)
                    .`sType$Default`()
                    .srcQueueFamilyIndex(VK_QUEUE_FAMILY_IGNORED)
                    .dstQueueFamilyIndex(VK_QUEUE_FAMILY_IGNORED)
                    .image(if (i == 0) image else guide[i - 1]!!.image)
                    .oldLayout(if (first) VK_IMAGE_LAYOUT_UNDEFINED else VK_IMAGE_LAYOUT_GENERAL)
                    .newLayout(VK_IMAGE_LAYOUT_GENERAL)
                    .srcAccessMask(
                        if (first) 0 else (VK_ACCESS_MEMORY_READ_BIT or VK_ACCESS_MEMORY_WRITE_BIT)
                    )
                    .dstAccessMask(VK_ACCESS_SHADER_WRITE_BIT)
                    .subresourceRange()
                    .set(VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1)
            }
            vkCmdPipelineBarrier(
                cmd,
                if (first) VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT
                else VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                0,
                null,
                null,
                start,
            )
            first = false
            val pc = s.malloc(116)
            pc.putFloat(x).putFloat(y).putFloat(z).putFloat(halfFov)
            vector(pc, forward, width.toFloat() / height)
            vector(pc, right, near)
            vector(pc, up, far)
            pc.putFloat(px).putFloat(py).putFloat(pz).putFloat(prevFov)
            vector(pc, prevForward, width.toFloat() / height)
            pc.putInt(samples).putInt(index).putFloat(cloudBase).putFloat(drift).putInt(seed).flip()
            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline)
            vkCmdBindDescriptorSets(
                cmd,
                VK_PIPELINE_BIND_POINT_COMPUTE,
                pipelineLayout,
                0,
                s.longs(set),
                null as IntBuffer?,
            )
            vkCmdPushConstants(cmd, pipelineLayout, VK_SHADER_STAGE_COMPUTE_BIT, 0, pc)
            vkCmdDispatch(cmd, (width + 7) / 8, (height + 7) / 8, 1)
            if (CONVENTIONAL && samples == 8) {
                barrier(
                    cmd,
                    s,
                    VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                    VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                    VK_ACCESS_SHADER_WRITE_BIT,
                    VK_ACCESS_SHADER_WRITE_BIT or VK_ACCESS_SHADER_READ_BIT,
                )
                vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, denoise)
                vkCmdPushConstants(
                    cmd,
                    pipelineLayout,
                    VK_SHADER_STAGE_COMPUTE_BIT,
                    0,
                    s.ints(seed),
                )
                vkCmdDispatch(cmd, (width + 7) / 8, (height + 7) / 8, 1)
            }
            if (index >= 0 && index < 3) {
                barrier(
                    cmd,
                    s,
                    VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                    VK_PIPELINE_STAGE_HOST_BIT,
                    VK_ACCESS_SHADER_WRITE_BIT,
                    VK_ACCESS_HOST_READ_BIT,
                )
            }
            barrier(
                cmd,
                s,
                VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                VK_PIPELINE_STAGE_TRANSFER_BIT,
                VK_ACCESS_MEMORY_READ_BIT or VK_ACCESS_MEMORY_WRITE_BIT,
                VK_ACCESS_TRANSFER_READ_BIT or VK_ACCESS_TRANSFER_WRITE_BIT,
            )
            if (CONVENTIONAL && index >= 0 && index < 8) {
                val result = VkBufferImageCopy.calloc(1, s)
                result
                    .get(0)
                    .bufferOffset(16L * guideFrameBytes + index.toLong() * width * height * 4)
                result.get(0).imageSubresource().set(VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1)
                result.get(0).imageExtent().set(width, height, 1)
                vkCmdCopyImageToBuffer(cmd, image, VK_IMAGE_LAYOUT_GENERAL, guideRead, result)
            }
            if (index >= 0) {
                var offset = index.toLong() * guideFrameBytes
                val imageRegion = VkBufferImageCopy.calloc(1, s)
                imageRegion.get(0).imageSubresource().set(VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1)
                imageRegion.get(0).imageExtent().set(width, height, 1)
                for (g in guide) {
                    imageRegion.get(0).bufferOffset(offset)
                    vkCmdCopyImageToBuffer(
                        cmd,
                        g!!.image,
                        VK_IMAGE_LAYOUT_GENERAL,
                        guideRead,
                        imageRegion,
                    )
                    offset += width.toLong() * height * g.bytesPerPixel
                }
                barrier(
                    cmd,
                    s,
                    VK_PIPELINE_STAGE_TRANSFER_BIT,
                    VK_PIPELINE_STAGE_HOST_BIT,
                    VK_ACCESS_TRANSFER_WRITE_BIT,
                    VK_ACCESS_HOST_READ_BIT,
                )
            }
            val region = VkImageCopy.calloc(1, s)
            region.get(0).srcSubresource().set(VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1)
            region.get(0).dstSubresource().set(VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1)
            region.get(0).extent().set(width, height, 1)
            vkCmdCopyImage(
                cmd,
                image,
                VK_IMAGE_LAYOUT_GENERAL,
                destination,
                VK_IMAGE_LAYOUT_GENERAL,
                region,
            )
            barrier(
                cmd,
                s,
                VK_PIPELINE_STAGE_TRANSFER_BIT,
                VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                VK_ACCESS_TRANSFER_WRITE_BIT,
                VK_ACCESS_MEMORY_READ_BIT or VK_ACCESS_MEMORY_WRITE_BIT,
            )
        }
    }

    fun binding(i: Int): me.snowmii.dlss.api.ImageBinding {
        val g = guide[i]
        return me.snowmii.dlss.api.ImageBinding(g!!.view, g.image, g.format)
    }

    fun verifyProbe() {
        MemoryStack.stackPush().use { s ->
            val ptr = s.mallocPointer(1)
            check(
                vkMapMemory(device, probeMemory, 0L, PROBE_BYTES.toLong(), 0, ptr),
                "probe result map",
            )
            try {
                val a = MemoryUtil.memFloatBuffer(ptr.get(0), PROBE_BYTES / 4)
                for (frame in 0 until 3) {
                    val base = frame * 144 * 8
                    var hits = 0
                    var lo = Float.POSITIVE_INFINITY
                    var hi = 0f
                    var maxMotion = 0f
                    var positive = 0
                    val unique = HashSet<Int>()
                    for (i in 0 until 144) {
                        val at = base + i * 8
                        for (j in 0 until 8) {
                            if (!java.lang.Float.isFinite(a.get(at + j)))
                                throw IllegalStateException("Invalid guide")
                        }
                        val z = a.get(at)
                        if (z == 0f) continue
                        hits++
                        val cardinal =
                            Math.abs(a.get(at + 1)) +
                                Math.abs(a.get(at + 2)) +
                                Math.abs(a.get(at + 3))
                        if (z < 0 || cardinal != 1f || a.get(at + 6) != 1f)
                            throw IllegalStateException("Invalid hit data: " + z + " / " + cardinal)
                        lo = Math.min(lo, z)
                        hi = Math.max(hi, z)
                        val mx = a.get(at + 4)
                        val my = a.get(at + 5)
                        if (mx > 20) {
                            positive++
                        }
                        maxMotion =
                            Math.max(
                                maxMotion,
                                (Math.hypot(mx.toDouble(), my.toDouble())).toFloat(),
                            )
                        unique.add((a.get(at + 7)).toInt())
                    }
                    System.out.printf(
                        "PRISM_GUIDE index=%d hits=%d depth=[%.4f,%.4f] materials=%d maxMotionPx=%.4f positiveX=%d%n",
                        frame,
                        hits,
                        lo,
                        hi,
                        unique.size,
                        maxMotion,
                        positive,
                    )
                    if (hits < 80 || unique.size < 3 || hi < lo + 3)
                        throw IllegalStateException("Not enough visible geometry")
                    if (
                        (if (frame == 1) (maxMotion < 30 || positive < hits * 0.8)
                        else (maxMotion > 0.02))
                    )
                        throw IllegalStateException(
                            "Unexpected reprojection: " + maxMotion + " / " + positive
                        )
                }
            } finally {
                vkUnmapMemory(device, probeMemory)
            }
        }
    }

    @Throws(java.io.IOException::class)
    fun exportGuides(path: java.nio.file.Path) {
        MemoryStack.stackPush().use { s ->
            java.nio.channels.FileChannel.open(
                    path,
                    java.nio.file.StandardOpenOption.CREATE_NEW,
                    java.nio.file.StandardOpenOption.WRITE,
                )
                .use { output ->
                    val ptr = s.mallocPointer(1)
                    check(
                        vkMapMemory(
                            device,
                            guideReadMemory,
                            0L,
                            16L * guideFrameBytes + 8L * width * height * 4,
                            0,
                            ptr,
                        ),
                        "history readback map",
                    )
                    try {
                        val buffer =
                            MemoryUtil.memByteBuffer(
                                ptr.get(0),
                                16 * guideFrameBytes + 8 * width * height * 4,
                            )
                        while (buffer.hasRemaining()) {
                            output.write(buffer)
                        }
                    } finally {
                        vkUnmapMemory(device, guideReadMemory)
                    }
                }
        }
    }

    fun verifyFullGuides() {
        MemoryStack.stackPush().use { s ->
            val ptr = s.mallocPointer(1)
            check(
                vkMapMemory(
                    device,
                    guideReadMemory,
                    0L,
                    16L * guideFrameBytes + 8L * width * height * 4,
                    0,
                    ptr,
                ),
                "full guide results map",
            )
            try {
                val bytes =
                    MemoryUtil.memByteBuffer(ptr.get(0), 16 * guideFrameBytes)
                        .order(ByteOrder.nativeOrder())
                        .order(ByteOrder.nativeOrder())
                val pixels = width * height
                for (frame in 0 until 3) {
                    val base = frame * guideFrameBytes
                    var hits = 0
                    var positive = 0
                    var maxMotion = 0f
                    var minDepth = 1f
                    var maxDepth = 0f
                    var maxRadiance = 0f
                    val colors = HashSet<Long>()
                    for (i in 0 until pixels) {
                        val hdr = base + i * 8
                        val alb = hdr + pixels * 8
                        val spec = alb + pixels * 8
                        val nrm = spec + pixels * 8
                        val dep = base + pixels * 32 + i * 4
                        val mov = dep + pixels * 4
                        for (c in 0 until 3) {
                            val h = java.lang.Float.float16ToFloat(bytes.getShort(hdr + 2 * c))
                            val a = java.lang.Float.float16ToFloat(bytes.getShort(alb + 2 * c))
                            if (
                                !java.lang.Float.isFinite(h) ||
                                    h < 0 ||
                                    !java.lang.Float.isFinite(a) ||
                                    a < 0 ||
                                    a > 1 ||
                                    (bytes.getShort(spec + 2 * c)).toInt() != 0
                            )
                                throw IllegalStateException("Invalid radiance or albedo")
                            maxRadiance = Math.max(maxRadiance, h)
                        }
                        val z = bytes.getFloat(dep)
                        if (!java.lang.Float.isFinite(z) || z < 0 || z > 1)
                            throw IllegalStateException("Invalid reverse-Z")
                        val mx = java.lang.Float.float16ToFloat(bytes.getShort(mov))
                        val my = java.lang.Float.float16ToFloat(bytes.getShort(mov + 2))
                        if (!java.lang.Float.isFinite(mx) || !java.lang.Float.isFinite(my))
                            throw IllegalStateException("Invalid motion")
                        if (z > 0) {
                            hits++
                            minDepth = Math.min(minDepth, z)
                            maxDepth = Math.max(maxDepth, z)
                            var cardinal = 0f
                            for (c in 0 until 3) {
                                cardinal +=
                                    Math.abs(
                                        java.lang.Float.float16ToFloat(bytes.getShort(nrm + 2 * c))
                                    )
                            }
                            if (
                                cardinal != 1f ||
                                    java.lang.Float.float16ToFloat(bytes.getShort(nrm + 6)) != 1f
                            )
                                throw IllegalStateException("Invalid primary normal/roughness")
                            if (mx > 20) {
                                positive++
                            }
                            colors.add(bytes.getLong(alb))
                        } else if (mx != 0f || my != 0f)
                            throw IllegalStateException("Sky has undefined-motion probe value")
                        maxMotion =
                            Math.max(
                                maxMotion,
                                (Math.hypot(mx.toDouble(), my.toDouble())).toFloat(),
                            )
                    }
                    if (
                        hits < pixels / 2 ||
                            hits >= pixels ||
                            colors.size < 3 ||
                            maxRadiance < 0.25f ||
                            !(maxDepth > minDepth)
                    )
                        throw IllegalStateException("Incomplete guide image")
                    if (
                        (if (frame == 1) (maxMotion < 30 || positive < hits * 0.8)
                        else (maxMotion > 0.02))
                    )
                        throw IllegalStateException("Guide image motion mismatch")
                    System.out.printf(
                        "PRISM_GUIDES_FULL frame=%d pixels=%d hits=%d emissiveMax=%.4f reverseZ=[%.5f,%.5f] colors=%d maxMotionPx=%.5f positive=%d%n",
                        frame,
                        pixels,
                        hits,
                        maxRadiance,
                        minDepth,
                        maxDepth,
                        colors.size,
                        maxMotion,
                        positive,
                    )
                }
            } finally {
                vkUnmapMemory(device, guideReadMemory)
            }
        }
    }

    override fun close() {
        if (denoise != 0L) {
            vkDestroyPipeline(device, denoise, null)
        }
        vkDestroyBuffer(device, history, null)
        vkFreeMemory(device, historyMemory, null)
        vkDestroyBuffer(device, guideRead, null)
        vkFreeMemory(device, guideReadMemory, null)
        for (g in guide) {
            vkDestroyImageView(device, g!!.view, null)
            vkDestroyImage(device, g.image, null)
            vkFreeMemory(device, g.memory, null)
        }
        vkDestroyBuffer(device, probe, null)
        vkFreeMemory(device, probeMemory, null)
        vkDestroyDescriptorPool(device, pool, null)
        vkDestroyPipeline(device, pipeline, null)
        vkDestroyPipelineLayout(device, pipelineLayout, null)
        vkDestroyDescriptorSetLayout(device, layout, null)
        vkDestroyBuffer(device, voxels, null)
        vkFreeMemory(device, voxelMemory, null)
        vkDestroyImageView(device, view, null)
        vkDestroyImage(device, image, null)
        vkFreeMemory(device, imageMemory, null)
    }

    companion object {
        private val CONVENTIONAL: Boolean = java.lang.Boolean.getBoolean("prism.denoise.compute")
        private val PROBE_BYTES: Int = 3 * 144 * 8 * 4

        private fun vector(b: ByteBuffer, v: Vector3fc?, w: Float) {
            b.putFloat(v!!.x()).putFloat(v.y()).putFloat(v.z()).putFloat(w)
        }

        private fun barrier(
            cmd: VkCommandBuffer,
            s: MemoryStack,
            sourceStages: Int,
            targetStages: Int,
            source: Int,
            target: Int,
        ) {
            val m = VkMemoryBarrier.calloc(1, s)
            m.get(0).`sType$Default`().srcAccessMask(source).dstAccessMask(target)
            vkCmdPipelineBarrier(cmd, sourceStages, targetStages, 0, m, null, null)
        }

        @JvmStatic
        fun check(result: Int, msg: String) {
            if (result != VK_SUCCESS) throw IllegalStateException(msg + ": " + result)
        }
    }
}
