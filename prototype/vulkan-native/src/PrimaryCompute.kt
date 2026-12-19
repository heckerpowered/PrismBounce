package prism.primary

import java.nio.*
import org.joml.Vector3fc
import org.lwjgl.system.MemoryStack
import org.lwjgl.system.MemoryUtil
import org.lwjgl.util.shaderc.Shaderc.*
import org.lwjgl.vulkan.*
import org.lwjgl.vulkan.KHRAccelerationStructure.*
import org.lwjgl.vulkan.KHRRayTracingPipeline.*
import org.lwjgl.vulkan.NVPartitionedAccelerationStructure.*
import org.lwjgl.vulkan.VK10.*

class PrimaryCompute : AutoCloseable {
    private val device: VkDevice
    private val hardware: HardwareScene?
    private val contacts: Boolean
    private val handles: java.util.ArrayList<Runnable> = ArrayList<Runnable>()
    private val memoryHandles: java.util.ArrayList<Long> = ArrayList<Long>()
    private val width: Int
    private val height: Int
    private val image: Long
    private val imageMemory: Long
    private val view: Long
    private val voxels: Long
    private val layout: Long
    private val pipelineLayout: Long
    private val pipeline: Long
    private val pool: Long
    private val set: Long
    private val probe: Long
    private val probeMemory: Long
    private var first: Boolean = true
    private var writeBank: Int = 0
    private var historyView: HistoryView? = null

    // Async RR alternates two renderers. Each bank must compare against
    // its own preceding dispatch, which can precede the last display frame.
    @JvmRecord
    private data class HistoryView(
        val x: Float,
        val y: Float,
        val z: Float,
        val fov: Float,
        val fx: Float,
        val fy: Float,
        val fz: Float,
        val rx: Float,
        val ry: Float,
        val rz: Float,
        val ux: Float,
        val uy: Float,
        val uz: Float,
        val samples: Int,
        val cloud: Float,
        val drift: Float,
        val sky: Float,
        val celestial: CelestialLighting,
    ) {
        // Compare the actual camera basis and quantized illumination sent to
        // the shader. Only sample jitter and the random stream may change.
        fun canAccumulateWith(old: HistoryView?): Boolean =
            old != null &&
                x == old.x &&
                y == old.y &&
                z == old.z &&
                fov == old.fov &&
                fx == old.fx &&
                fy == old.fy &&
                fz == old.fz &&
                rx == old.rx &&
                ry == old.ry &&
                rz == old.rz &&
                ux == old.ux &&
                uy == old.uy &&
                uz == old.uz &&
                samples == old.samples &&
                cloud == old.cloud &&
                drift == old.drift &&
                sky == old.sky &&
                celestial.phaseCode() == old.celestial.phaseCode() &&
                celestial.packedAngles() == old.celestial.packedAngles()

        fun resetReason(old: HistoryView?): String? {
            if (old == null) return "initial"
            val dx = x - old.x
            val dy = y - old.y
            val dz = z - old.z
            if (
                dx * dx + dy * dy + dz * dz > 256 ||
                    fx * old.fx + fy * old.fy + fz * old.fz < 0.5f ||
                    fov > 2 * old.fov ||
                    old.fov > 2 * fov
            )
                return "camera-cut"
            if (
                Math.abs(cloud - old.cloud) > 0.125f ||
                    Math.abs(drift - old.drift) > 8 ||
                    sky != old.sky
            )
                return "sky-change"
            return celestial.resetReason(old.celestial)
        }
    }

    private val reservoirs: ReservoirLayout
    private val sceneDefines: String
    private val history: Long
    private val pathMedia: Boolean
    private val densityGrid: Boolean
    private val accumulate: Boolean
    private val layerBits: Int
    private var cameraMedia: Long = 0L
    private val transport: TransportPasses?
    private var sharc: SharcCache? = null
    private val imageFamilies: IntArray
    private val dispatch: PathDispatch
    private val shaderStage: Int
    private val pipelineStage: Int
    private val bindPoint: Int
    private var rayGen: RayGenDispatch? = null

    @JvmRecord
    private data class Guide(
        val image: Long,
        val memory: Long,
        val view: Long,
        val format: Int,
        val bytesPerPixel: Int,
    )

    private val guide: Array<Guide?>
    private val photo: VcmPass?
    private val lightTree: GpuLightTree?
    private val cameraSnapshot: ByteArray = ByteArray(128)

    @Throws(Exception::class)
    constructor(
        device: VkDevice,
        width: Int,
        height: Int,
        map: IntArray,
        hardware: HardwareScene?,
        contacts: Boolean,
        dispatch: PathDispatch,
        writeGuides: Boolean,
    ) : this(
        device,
        width,
        height,
        map,
        hardware,
        contacts,
        dispatch,
        IntArray(0),
        0L,
        writeGuides,
    ) {}

    @Throws(Exception::class)
    constructor(
        device: VkDevice,
        width: Int,
        height: Int,
        map: IntArray,
        hardware: HardwareScene?,
        contacts: Boolean,
        dispatch: PathDispatch,
        imageFamilies: IntArray,
    ) : this(device, width, height, map, hardware, contacts, dispatch, imageFamilies, 0L, true) {}

    /** Photo pipelines borrow this immutable scene on its original queue. */
    @Throws(Exception::class)
    fun photograph(width: Int, height: Int, scene: IntArray): PrimaryCompute =
        PrimaryCompute(
            device,
            width,
            height,
            scene,
            hardware,
            contacts,
            PathDispatch.Compute,
            imageFamilies,
            voxels,
            false,
        )

    @Throws(Exception::class)
    private constructor(
        device: VkDevice,
        width: Int,
        height: Int,
        map: IntArray,
        hardware: HardwareScene?,
        contacts: Boolean,
        dispatch: PathDispatch,
        imageFamilies: IntArray,
        borrowedScene: Long,
        writeGuides: Boolean,
    ) {
        val capturing = borrowedScene != 0L
        val glass = map[map.size - 4]
        pathMedia = TransportSettings.PATH_MEDIA && map[glass] > 0
        densityGrid = pathMedia && TransportMedia.hasDensity(map)
        layerBits = if (pathMedia) TransportMedia.layerBits(map) else 0
        val guideCount =
            if (TransportSettings.REALTIME && !(TransportSettings.OPTICAL_MOTION && pathMedia)) 5
            else 6
        guide = arrayOfNulls<PrimaryCompute.Guide>(if (writeGuides) guideCount else 0)
        this.imageFamilies = imageFamilies.clone()
        this.device = device
        this.width = width
        this.height = height
        this.hardware = hardware
        this.contacts = contacts
        this.dispatch = dispatch
        this.shaderStage =
            (VK_SHADER_STAGE_COMPUTE_BIT or
                (if (dispatch.isRayGen()) VK_SHADER_STAGE_RAYGEN_BIT_KHR else 0))
        this.pipelineStage =
            (VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT or
                (if (dispatch.isRayGen()) VK_PIPELINE_STAGE_RAY_TRACING_SHADER_BIT_KHR else 0))
        this.bindPoint =
            if (dispatch.isRayGen()) VK_PIPELINE_BIND_POINT_RAY_TRACING_KHR
            else VK_PIPELINE_BIND_POINT_COMPUTE
        try {
            MemoryStack.stackPush().use { s ->
                val asIndex = 3 + guide.size
                val historyIndex = asIndex + (if (hardware == null) 0 else 2)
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
                share(img, s)
                img.extent().set(width, height, 1)
                check(vkCreateImage(device, img, null, out), "image")
                image = out.get(0)
                handles.add { vkDestroyImage(device, image, null) }
                val req = VkMemoryRequirements.calloc(s)
                vkGetImageMemoryRequirements(device, image, req)
                imageMemory = allocate(s, req, MemoryPlacement.DEVICE)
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
                handles.add { vkDestroyImageView(device, view, null) }
                if (writeGuides) {
                    guide[0] = newGuide(s, VK_FORMAT_R16G16B16A16_SFLOAT, 8)
                    guide[1] = newGuide(s, VK_FORMAT_R16G16B16A16_SFLOAT, 8)
                    guide[2] = newGuide(s, VK_FORMAT_R16G16B16A16_SFLOAT, 8)
                    guide[3] = newGuide(s, VK_FORMAT_R16G16B16A16_SFLOAT, 8)
                    guide[4] = newGuide(s, VK_FORMAT_R32_SFLOAT, 4)
                    if (guide.size > 5) {
                        guide[5] = newGuide(s, VK_FORMAT_R16G16_SFLOAT, 4)
                    }
                }
                val deviceProps = VkPhysicalDeviceProperties.calloc(s)
                vkGetPhysicalDeviceProperties(device.getPhysicalDevice(), deviceProps)
                val maxRange = Integer.toUnsignedLong(deviceProps.limits().maxStorageBufferRange())
                // One extra uvec4 at the end of binding 11 belongs to the current
                // camera. It must never alias the two history banks or spatial data.
                val mediumBytes = if (pathMedia) 16 else 0
                reservoirs =
                    if (capturing) ReservoirLayout(ReservoirLayout.Mode.INDEPENDENT, 0, 16L)
                    else ReservoirLayout.choose(width, height, maxRange - mediumBytes, map)
                val sceneRealtime = reservoirs.mode == ReservoirLayout.Mode.SCENE_REALTIME
                val grid =
                    if (sceneRealtime) EmitterGrid.build(map, maxRange / 4 - map.size)
                    else IntArray(0)
                sceneDefines =
                    if (sceneRealtime) {
                        val parallel = FogGlassPlanes.onlyParallelTransmission(map)
                        val offset = if (grid.isEmpty()) 0 else map.size
                        System.out.printf(
                            "PRISM_REALTIME gridBytes=%d parallelGlass=%b%n",
                            grid.size * 4L,
                            parallel,
                        )
                        buildString {
                            append("#define PRISM_RESTIR_MODE ${reservoirs.shaderMode()}\n")
                            append("#define PRISM_GRID_OFFSET ${offset}u\n")
                            if (parallel) append("#define PRISM_PARALLEL_GLASS 1\n")
                        }
                    } else ""
                val bytes = 4L * (map.size + grid.size)
                if (bytes > maxRange)
                    throw IllegalArgumentException(
                        "Scene including lighting and far terrain exceeds maxStorageBufferRange"
                    )
                if (capturing) {
                    voxels = borrowedScene
                } else {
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
                    handles.add { vkDestroyBuffer(device, voxels, null) }
                    vkGetBufferMemoryRequirements(device, voxels, req)
                    val voxelMemory = allocate(s, req, MemoryPlacement.MAPPED_SCENE)
                    check(vkBindBufferMemory(device, voxels, voxelMemory, 0L), "terrain bind")
                    val address = s.mallocPointer(1)
                    check(vkMapMemory(device, voxelMemory, 0L, bytes, 0, address), "terrain map")
                    MemoryUtil.memIntBuffer(address.get(0), map.size + grid.size).put(map).put(grid)
                    vkUnmapMemory(device, voxelMemory)
                }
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
                handles.add { vkDestroyBuffer(device, probe, null) }
                vkGetBufferMemoryRequirements(device, probe, req)
                probeMemory = allocate(s, req, MemoryPlacement.HOST)
                check(vkBindBufferMemory(device, probe, probeMemory, 0L), "probe bind")
                val emission = 2 + map[0] + map[1]
                var sdk: String? =
                    if (capturing || TransportSettings.VOLUME_WALK || sceneRealtime) null
                    else SharcSources.load(device)
                photo =
                    if (capturing)
                        VcmPass(
                            width,
                            height,
                            maxRange,
                            TransportTables.hasSubsurface(map),
                            this::storageBuffer,
                        )
                    else null
                transport =
                    if (reservoirs.combined())
                        TransportPasses(
                            device,
                            width,
                            height,
                            reservoirs,
                            map[emission + 3],
                            maxRange,
                            this::storageBuffer,
                        )
                    else null
                val extra =
                    if (photo != null) photo.storage()
                    else
                        (if (transport != null) transport.storage()
                        else java.util.List.of<TransportPasses.Storage>())
                val cacheIndex = historyIndex + 1 + extra.size
                var storageCount = cacheIndex - (1 + guide.size) - (if (hardware == null) 0 else 1)
                val storageLimit =
                    Math.min(
                        deviceProps.limits().maxPerStageDescriptorStorageBuffers(),
                        deviceProps.limits().maxDescriptorSetStorageBuffers(),
                    )
                if (storageCount > storageLimit)
                    throw IllegalArgumentException(
                        "Too many storage buffers for the selected transport profile"
                    )
                if (sdk != null && storageCount == storageLimit) {
                    System.out.println("PRISM_SHARC_DISABLED reason=descriptor-limit")
                    sdk = null
                }
                val bindingCount = cacheIndex + (if (sdk == null) 0 else 1)
                if (sdk != null) {
                    storageCount++
                }
                val wantsAccumulation = !capturing && !writeGuides && TransportSettings.ACCUMULATE
                val accumulationBytes =
                    if (wantsAccumulation)
                        reservoirs.accumulationBytes(width, height, maxRange - mediumBytes)
                    else 0L
                accumulate = accumulationBytes > 0
                if (wantsAccumulation) {
                    System.out.printf(
                        "PRISM_ACCUMULATION enabled=%b bytes=%d%s%n",
                        accumulate,
                        accumulationBytes,
                        if (accumulate) "" else " reason=history-budget-or-device-range",
                    )
                }
                val historyBytes = reservoirs.bytes + accumulationBytes + mediumBytes
                var historyUsage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT
                if (reservoirs.guided()) {
                    historyUsage = historyUsage or VK_BUFFER_USAGE_TRANSFER_DST_BIT
                }
                check(
                    vkCreateBuffer(
                        device,
                        VkBufferCreateInfo.calloc(s)
                            .`sType$Default`()
                            .size(historyBytes)
                            .usage(historyUsage)
                            .sharingMode(VK_SHARING_MODE_EXCLUSIVE),
                        null,
                        out,
                    ),
                    "reservoir buffer",
                )
                history = out.get(0)
                handles.add { vkDestroyBuffer(device, history, null) }
                vkGetBufferMemoryRequirements(device, history, req)
                val historyMemory = allocate(s, req, MemoryPlacement.DEVICE)
                check(vkBindBufferMemory(device, history, historyMemory, 0L), "reservoir memory")
                val asDescriptorType =
                    if (hardware != null && hardware.partitioned())
                        VK_DESCRIPTOR_TYPE_PARTITIONED_ACCELERATION_STRUCTURE_NV
                    else VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR
                val bindings = VkDescriptorSetLayoutBinding.calloc(bindingCount, s)
                bindings
                    .get(0)
                    .binding(0)
                    .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE)
                    .descriptorCount(1)
                    .stageFlags(shaderStage)
                bindings
                    .get(1)
                    .binding(1)
                    .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
                    .descriptorCount(1)
                    .stageFlags(shaderStage)
                bindings
                    .get(2)
                    .binding(2)
                    .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
                    .descriptorCount(1)
                    .stageFlags(shaderStage)
                for (i in 0 until guide.size) {
                    bindings
                        .get(i + 3)
                        .binding(i + 3)
                        .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE)
                        .descriptorCount(1)
                        .stageFlags(shaderStage)
                }
                if (hardware != null) {
                    bindings
                        .get(asIndex)
                        .binding(9)
                        .descriptorType(asDescriptorType)
                        .descriptorCount(1)
                        .stageFlags(shaderStage)
                    bindings
                        .get(asIndex + 1)
                        .binding(10)
                        .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
                        .descriptorCount(1)
                        .stageFlags(shaderStage)
                }
                bindings
                    .get(historyIndex)
                    .binding(11)
                    .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
                    .descriptorCount(1)
                    .stageFlags(shaderStage)
                for (i in 0 until extra.size) {
                    bindings
                        .get(historyIndex + 1 + i)
                        .binding(extra.get(i).binding)
                        .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
                        .descriptorCount(1)
                        .stageFlags(shaderStage)
                }
                if (sdk != null) {
                    bindings
                        .get(cacheIndex)
                        .binding(SharcSources.ADDRESS_BINDING)
                        .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
                        .descriptorCount(1)
                        .stageFlags(shaderStage)
                }
                check(
                    vkCreateDescriptorSetLayout(
                        device,
                        VkDescriptorSetLayoutCreateInfo.calloc(s)
                            .`sType$Default`()
                            .pBindings(bindings),
                        null,
                        out,
                    ),
                    "descriptor layout",
                )
                layout = out.get(0)
                handles.add { vkDestroyDescriptorSetLayout(device, layout, null) }
                val push = VkPushConstantRange.calloc(1, s)
                push.get(0).stageFlags(shaderStage).offset(0).size(128)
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
                handles.add { vkDestroyPipelineLayout(device, pipelineLayout, null) }
                lightTree =
                    if (!capturing && TransportSettings.GPU_LIGHT_TREE && map[emission + 3] > 0)
                        GpuLightTree(map[emission + 3], this::computePass)
                    else null
                pipeline = compileWithOptionalCache(s, sdk)
                if (rayGen != null) {
                    handles.add(rayGen!!::close)
                } else {
                    handles.add { vkDestroyPipeline(device, pipeline, null) }
                }
                val sizes = VkDescriptorPoolSize.calloc(if (hardware == null) 2 else 3, s)
                sizes.get(0).type(VK_DESCRIPTOR_TYPE_STORAGE_IMAGE).descriptorCount(1 + guide.size)
                sizes.get(1).type(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER).descriptorCount(storageCount)
                if (hardware != null) {
                    sizes.get(2).type(asDescriptorType).descriptorCount(1)
                }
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
                handles.add { vkDestroyDescriptorPool(device, pool, null) }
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
                val writes =
                    VkWriteDescriptorSet.calloc(cacheIndex + (if (sharc == null) 0 else 1), s)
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
                if (hardware != null) {
                    val acceleration =
                        if (hardware.partitioned())
                            VkWriteDescriptorSetPartitionedAccelerationStructureNV.calloc(s)
                                .`sType$Default`()
                                .pAccelerationStructures(s.longs(hardware.descriptor()))
                                .address()
                        else
                            VkWriteDescriptorSetAccelerationStructureKHR.calloc(s)
                                .`sType$Default`()
                                .pAccelerationStructures(s.longs(hardware.descriptor()))
                                .address()
                    writes
                        .get(asIndex)
                        .`sType$Default`()
                        .dstSet(set)
                        .dstBinding(9)
                        .descriptorType(asDescriptorType)
                        .descriptorCount(1)
                        .pNext(acceleration)
                    val primitiveMap = VkDescriptorBufferInfo.calloc(1, s)
                    primitiveMap
                        .get(0)
                        .buffer(hardware.primitiveMap())
                        .offset(0L)
                        .range(hardware.primitiveMapBytes())
                    writes
                        .get(asIndex + 1)
                        .`sType$Default`()
                        .dstSet(set)
                        .dstBinding(10)
                        .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
                        .descriptorCount(1)
                        .pBufferInfo(primitiveMap)
                }
                val historyInfo = VkDescriptorBufferInfo.calloc(1, s)
                historyInfo.get(0).buffer(history).offset(0L).range(historyBytes)
                writes
                    .get(historyIndex)
                    .`sType$Default`()
                    .dstSet(set)
                    .dstBinding(11)
                    .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
                    .descriptorCount(1)
                    .pBufferInfo(historyInfo)
                for (i in 0 until extra.size) {
                    val storage = extra.get(i)
                    val info = VkDescriptorBufferInfo.calloc(1, s)
                    info.get(0).buffer(storage.buffer).offset(0L).range(storage.bytes)
                    writes
                        .get(historyIndex + 1 + i)
                        .`sType$Default`()
                        .dstSet(set)
                        .dstBinding(storage.binding)
                        .descriptorType(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER)
                        .descriptorCount(1)
                        .pBufferInfo(info)
                }
                sharc?.writeAddressDescriptor(s, writes.get(cacheIndex), set)
                vkUpdateDescriptorSets(device, writes, null)
                if (!capturing) {
                    System.out.printf(
                        "PRISM_RESTIR mode=%s tile=%d historyBytes=%d%n",
                        reservoirs.mode,
                        reservoirs.tileSize,
                        historyBytes,
                    )
                }
                if (!capturing && pathMedia) {
                    System.out.printf(
                        "PRISM_MEDIA layerBits=%d capacity=%d densityGrid=%b%n",
                        layerBits,
                        1 + 3 * (32 / layerBits),
                        densityGrid,
                    )
                }
            }
        } catch (failure: Throwable) {
            if (failure !is Exception && failure !is Error) throw failure
            close()
            throw failure
        }
    }

    private fun share(info: VkImageCreateInfo, s: MemoryStack) {
        if (imageFamilies.size == 2) {
            info.sharingMode(VK_SHARING_MODE_CONCURRENT).pQueueFamilyIndices(s.ints(*imageFamilies))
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
        share(info, s)
        info.extent().set(width, height, 1)
        check(vkCreateImage(device, info, null, out), "guide image")
        val imageHandle = out.get(0)
        handles.add { vkDestroyImage(device, imageHandle, null) }
        val req = VkMemoryRequirements.calloc(s)
        vkGetImageMemoryRequirements(device, imageHandle, req)
        val memory = allocate(s, req, MemoryPlacement.DEVICE)
        check(vkBindImageMemory(device, imageHandle, memory, 0L), "guide image bind")
        val viewInfo =
            VkImageViewCreateInfo.calloc(s)
                .`sType$Default`()
                .image(imageHandle)
                .viewType(VK_IMAGE_VIEW_TYPE_2D)
                .format(format)
        viewInfo.subresourceRange().set(VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1)
        check(vkCreateImageView(device, viewInfo, null, out), "guide image view")
        val viewHandle = out.get(0)
        handles.add { vkDestroyImageView(device, viewHandle, null) }
        return Guide(imageHandle, memory, viewHandle, format, stride)
    }

    private fun allocate(
        s: MemoryStack,
        req: VkMemoryRequirements,
        placement: MemoryPlacement,
    ): Long {
        val info = VkMemoryAllocateInfo.calloc(s).`sType$Default`()
        val handle = placement.allocate(device, s, req, info, "allocate")
        memoryHandles.add(handle)
        return handle
    }

    private fun storageBuffer(bytes: Long, usage: Int): Long {
        MemoryStack.stackPush().use { s ->
            val out = s.mallocLong(1)
            check(
                vkCreateBuffer(
                    device,
                    VkBufferCreateInfo.calloc(s)
                        .`sType$Default`()
                        .size(bytes)
                        .usage(usage)
                        .sharingMode(VK_SHARING_MODE_EXCLUSIVE),
                    null,
                    out,
                ),
                "transport buffer",
            )
            val handle = out.get(0)
            handles.add { vkDestroyBuffer(device, handle, null) }
            val req = VkMemoryRequirements.calloc(s)
            vkGetBufferMemoryRequirements(device, handle, req)
            val memory = allocate(s, req, MemoryPlacement.DEVICE)
            check(vkBindBufferMemory(device, handle, memory, 0L), "transport memory")
            return handle
        }
    }

    private fun computePass(source: String, name: String): Long {
        MemoryStack.stackPush().use { s ->
            val handle = compileModule(s, source, name, true, false)
            handles.add { vkDestroyPipeline(device, handle, null) }
            return handle
        }
    }

    @Throws(Exception::class)
    private fun compileWithOptionalCache(s: MemoryStack, sdk: String?): Long {
        if (sdk == null) return compile(s, null)
        // This attempt owns only the cache and pipelines created after the
        // checkpoint. No commands have been submitted. The second set of
        // shaders has no static reference to the reserved cache binding.
        val checkpoint = handles.size
        try {
            MemoryStack.stackPush().use { attempt ->
                return compile(attempt, sdk)
            }
        } catch (failure: Exception) {
            if (failure is VulkanFailure && failure.result == VK_ERROR_DEVICE_LOST) throw failure
            releaseHandlesAfter(checkpoint)
            sharc = null
            System.out.printf(
                "PRISM_SHARC_DISABLED reason=pipeline-or-allocation detail=%s%n",
                failure.message,
            )
            try {
                return compile(s, null)
            } catch (retry: Exception) {
                retry.addSuppressed(failure)
                throw retry
            }
        }
    }

    @Throws(Exception::class)
    private fun compile(s: MemoryStack, sdk: String?): Long {
        var source: String
        val resource =
            if (sceneDefines.isEmpty()) "/prism-primary.comp" else "/transport/scene-realtime.comp"
        PrimaryCompute::class.java.getResourceAsStream(resource).use { input ->
            if (input == null) throw IllegalStateException("Missing path tracing kernel")
            var kernel = String(input.readAllBytes(), java.nio.charset.StandardCharsets.UTF_8)
            if (sceneDefines.isNotEmpty())
                kernel = kernel.replace("#version 450", "#version 450\n" + sceneDefines)
            if (pathMedia) {
                kernel =
                    kernel.replace(
                        "#version 450",
                        "#version 450\n#define PRISM_MEDIA 1\n#define PRISM_LAYER_BITS " + layerBits,
                    )
            }
            if (densityGrid) {
                kernel =
                    kernel.replace("#version 450", "#version 450\n#define PRISM_DENSITY_GRID 1")
            }
            if (accumulate) {
                kernel =
                    kernel.replace(
                        "#version 450",
                        "#version 450\n#define PRISM_ACCUMULATION_BASE " +
                            (reservoirs.bytes / 16) +
                            "u",
                    )
            }
            if (hasOpticalMotion()) {
                kernel =
                    kernel.replace("#version 450", "#version 450\n#define PRISM_OPTICAL_MOTION 1")
            }
            if (guide.size == 0) {
                kernel =
                    kernel.replace(
                        "#version 450",
                        "#version 450\n#define PRISM_NATIVE_OUTPUT_ONLY 1",
                    )
            }
            source =
                if (hardware != null && hardware.khrMicromap())
                    kernel.replace("#version 450", "#version 450\n#define PRISM_KHR_OMM 1")
                else kernel
        }
        var active =
            dispatch.shaderSource(
                source,
                hardware != null,
                contacts,
                hardware != null && hardware.clustered(),
            )
        val compute =
            if (dispatch.isRayGen())
                PathDispatch.Compute.shaderSource(source, true, contacts, hardware!!.clustered())
            else active
        if (pathMedia) {
            val start = compute.indexOf('\n') + 1
            cameraMedia =
                computePass(
                    compute.substring(0, start) +
                        "#define PASS_CAMERA_MEDIA 1\n" +
                        compute.substring(start),
                    "camera-media.comp",
                )
        }
        if (photo != null) {
            val camera = photo.compile(compute, this::computePass)
            return compileModule(s, camera, "f2-camera.comp", true, false)
        }
        if (sdk != null) {
            val programs = SharcSources.assemble(compute, sdk)
            sharc = SharcCache(device, programs, this::computePass)
            handles.add(sharc!!::close)
            active = SharcSources.query(active, sdk)
        }
        if (transport != null) {
            transport.compile(compute, sdk, this::computePass)
            active = transport.specialize(active, "PASS_SHADE")
        } else if (!reservoirs.definitions.isEmpty()) {
            val start = active.indexOf('\n') + 1
            active = active.substring(0, start) + reservoirs.definitions + active.substring(start)
        }
        val name = if (dispatch.isRayGen()) "prism-primary.rgen" else "prism-primary.comp"
        return compileModule(
            s,
            active,
            name,
            hardware != null || transport != null || sdk != null,
            dispatch.isRayGen(),
        )
    }

    private fun compileModule(
        s: MemoryStack,
        source: String,
        name: String,
        vulkan12: Boolean,
        rayGeneration: Boolean,
    ): Long {
        val out = s.mallocLong(1)
        val compiler = shaderc_compiler_initialize()
        if (compiler == 0L) throw IllegalStateException("No shaderc")
        var result = 0L
        var options = 0L
        try {
            if (vulkan12) {
                options = shaderc_compile_options_initialize()
                if (options == 0L) throw IllegalStateException("No shaderc options")
                shaderc_compile_options_set_target_env(
                    options,
                    shaderc_target_env_vulkan,
                    shaderc_env_version_vulkan_1_2,
                )
            }
            val sourceBytes = MemoryUtil.memUTF8(source, false)
            try {
                result =
                    shaderc_compile_into_spv(
                        compiler,
                        sourceBytes,
                        if (rayGeneration) shaderc_raygen_shader else shaderc_compute_shader,
                        s.UTF8(name),
                        s.UTF8("main"),
                        options,
                    )
            } finally {
                MemoryUtil.memFree(sourceBytes)
            }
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
                if (rayGeneration) {
                    rayGen = RayGenDispatch(device, pipelineLayout, module, width, height)
                    return rayGen!!.pipeline()
                }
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
            if (options != 0L) {
                shaderc_compile_options_release(options)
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
        skyScale: Float,
        celestial: CelestialLighting,
    ): Boolean {
        val reset =
            recordTrace(
                cmd,
                x,
                y,
                z,
                halfFov,
                forward,
                right,
                up,
                px,
                py,
                pz,
                prevFov,
                prevForward,
                index,
                near,
                far,
                cloudBase,
                drift,
                seed,
                samples,
                skyScale,
                celestial,
            )
        copyToMain(cmd, destination)
        return reset
    }

    fun recordTrace(
        cmd: VkCommandBuffer,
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
        skyScale: Float,
        celestial: CelestialLighting,
    ): Boolean {
        MemoryStack.stackPush().use { s ->
            if (hardware != null) {
                hardware.recordScene(cmd)
            }
            if (first && lightTree != null) {
                lightTree.record(cmd, set, pipelineLayout, shaderStage, pipelineStage)
            }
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
                pipelineStage,
                0,
                null,
                null,
                start,
            )
            // Banks belong to this dispatch stream, including in alternating async slots.
            val current =
                HistoryView(
                    x,
                    y,
                    z,
                    halfFov,
                    forward.x(),
                    forward.y(),
                    forward.z(),
                    right.x(),
                    right.y(),
                    right.z(),
                    up.x(),
                    up.y(),
                    up.z(),
                    samples,
                    cloudBase,
                    drift,
                    skyScale,
                    celestial,
                )
            val previous = historyView
            val retainRadiance = accumulate && current.canAccumulateWith(previous)
            val reset = current.resetReason(previous)
            if (
                reset != null && (previous == null || celestial.phase !== previous.celestial.phase)
            ) {
                System.out.printf(
                    "PRISM_CELESTIAL mode=%s phase=%s sunRadians=%.4f moonRadians=%.4f%n",
                    if (celestial.phase == null) "fixed" else "world",
                    if (celestial.phase == null) "none" else celestial.phase.getSerializedName(),
                    celestial.sunRadians,
                    celestial.moonRadians,
                )
            }
            // The capture's closed volumes are static. Camera rotation,
            // exposure and changing sky illumination do not change membership.
            val updateMedia =
                pathMedia &&
                    (previous == null || x != previous.x || y != previous.y || z != previous.z)
            historyView = current
            val historyEnabled = reservoirs.tileSize != 0 || reservoirs.guided()
            val historyState = if (historyEnabled) writeBank + (if (reset == null) 2 else 0) else -1
            if (!first && (historyState >= 0 || updateMedia || accumulate)) {
                val clearing = reservoirs.guided() || (reset != null && transport != null)
                barrier(
                    cmd,
                    s,
                    pipelineStage,
                    pipelineStage or (if (clearing) VK_PIPELINE_STAGE_TRANSFER_BIT else 0),
                    VK_ACCESS_SHADER_READ_BIT or VK_ACCESS_SHADER_WRITE_BIT,
                    (VK_ACCESS_SHADER_READ_BIT or VK_ACCESS_SHADER_WRITE_BIT) or
                        (if (clearing) VK_ACCESS_TRANSFER_WRITE_BIT else 0),
                )
            }
            if (reservoirs.guided()) {
                clearGuideBank(cmd, s)
            }
            writeBank = writeBank xor 1
            first = false
            val pc = s.malloc(128)
            pc.putFloat(x).putFloat(y).putFloat(z).putFloat(halfFov)
            vector(pc, forward, width.toFloat() / height)
            vector(pc, right, near)
            vector(pc, up, far)
            pc.putFloat(px).putFloat(py).putFloat(pz).putFloat(prevFov)
            // A resize replaces the renderer. Both views therefore use the same
            // aspect ratio, leaving one word for the two orbit angles.
            pc.putFloat(prevForward!!.x())
                .putFloat(prevForward.y())
                .putFloat(prevForward.z())
                .putInt(celestial.packedAngles())
            var sampleWord = (samples or ((index and 255) shl 8)) or (celestial.phaseCode() shl 16)
            if (retainRadiance) {
                sampleWord = sampleWord or Integer.MIN_VALUE
            }
            pc.putInt(sampleWord)
                .putInt(SamplePattern.jitter(seed))
                .putFloat(cloudBase)
                .putFloat(drift)
                .putInt(seed)
                .putFloat(skyScale)
            pc.putInt(historyState).putInt(reservoirs.shaderMode()).flip()
            if (TransportSettings.F2_VCM) {
                pc.get(0, cameraSnapshot)
            }
            vkCmdPushConstants(cmd, pipelineLayout, shaderStage, 0, pc)
            if (transport != null || sharc != null || updateMedia) {
                vkCmdBindDescriptorSets(
                    cmd,
                    VK_PIPELINE_BIND_POINT_COMPUTE,
                    pipelineLayout,
                    0,
                    s.longs(set),
                    null as IntBuffer?,
                )
                if (updateMedia) {
                    recordCameraMedia(cmd)
                }
                sharc?.record(cmd, width, height, reset, pipelineStage)
                if (transport != null) {
                    transport.beforeTrace(cmd, historyState < 2, pipelineStage)
                }
            }
            val stripHeight = if (transport == null) height else transport.stripHeight()
            var firstRow = 0
            while (firstRow < height) {
                val rows = Math.min(stripHeight, height - firstRow)
                if (transport != null) {
                    transport.traceStrip(cmd, firstRow, rows, pipelineStage)
                }
                vkCmdBindPipeline(cmd, bindPoint, pipeline)
                vkCmdBindDescriptorSets(
                    cmd,
                    bindPoint,
                    pipelineLayout,
                    0,
                    s.longs(set),
                    null as IntBuffer?,
                )
                if (rayGen == null) {
                    vkCmdDispatch(cmd, (width + 7) / 8, (rows + 7) / 8, 1)
                } else {
                    rayGen!!.record(cmd, s, width, rows)
                }
                firstRow += stripHeight
            }
            if (transport != null) {
                transport.afterTrace(cmd, pipelineStage)
            }
            if (index >= 0 && index < 3) {
                barrier(
                    cmd,
                    s,
                    pipelineStage,
                    VK_PIPELINE_STAGE_HOST_BIT,
                    VK_ACCESS_SHADER_WRITE_BIT,
                    VK_ACCESS_HOST_READ_BIT,
                )
            }
            return reset != null
        }
    }

    private fun clearGuideBank(cmd: VkCommandBuffer, s: MemoryStack) {
        // Leave the read bank, linear accumulation and camera medium tail intact.
        val bytes = reservoirs.bytes / 2
        vkCmdFillBuffer(cmd, history, writeBank * bytes, bytes, 0)
        barrier(
            cmd,
            s,
            VK_PIPELINE_STAGE_TRANSFER_BIT,
            pipelineStage,
            VK_ACCESS_TRANSFER_WRITE_BIT,
            VK_ACCESS_SHADER_READ_BIT or VK_ACCESS_SHADER_WRITE_BIT,
        )
    }

    private fun recordCameraMedia(cmd: VkCommandBuffer) {
        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, cameraMedia)
        vkCmdDispatch(cmd, 1, 1, 1)
        TransportPasses.sync(cmd, pipelineStage)
    }

    fun snapshotCamera(): ByteArray = cameraSnapshot.clone()

    fun recordPhoto(cmd: VkCommandBuffer, camera: ByteArray, step: Int): Boolean {
        MemoryStack.stackPush().use { s ->
            if (step == 0) {
                val start = VkImageMemoryBarrier.calloc(1, s)
                start
                    .get(0)
                    .`sType$Default`()
                    .srcQueueFamilyIndex(VK_QUEUE_FAMILY_IGNORED)
                    .dstQueueFamilyIndex(VK_QUEUE_FAMILY_IGNORED)
                    .image(image)
                    .oldLayout(VK_IMAGE_LAYOUT_UNDEFINED)
                    .newLayout(VK_IMAGE_LAYOUT_GENERAL)
                    .dstAccessMask(VK_ACCESS_SHADER_WRITE_BIT)
                    .subresourceRange()
                    .set(VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1)
                vkCmdPipelineBarrier(
                    cmd,
                    VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                    pipelineStage,
                    0,
                    null,
                    null,
                    start,
                )
            }
            vkCmdBindDescriptorSets(
                cmd,
                VK_PIPELINE_BIND_POINT_COMPUTE,
                pipelineLayout,
                0,
                s.longs(set),
                null as IntBuffer?,
            )
            val snapshot = s.malloc(128).put(camera).flip()
            if (step == 0 && pathMedia) {
                vkCmdPushConstants(cmd, pipelineLayout, shaderStage, 0, snapshot)
                recordCameraMedia(cmd)
            }
            return photo!!.record(cmd, pipelineLayout, pipeline, snapshot, step)
        }
    }

    fun copyToMain(cmd: VkCommandBuffer, destination: Long) {
        MemoryStack.stackPush().use { s ->
            // RR samples the guide images directly. The display copy only
            // reads the RGBA8 image and cannot make the other writes visible.
            var readers = VK_PIPELINE_STAGE_TRANSFER_BIT
            var access = VK_ACCESS_TRANSFER_READ_BIT or VK_ACCESS_TRANSFER_WRITE_BIT
            if (guide.size != 0) {
                readers = readers or VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT
                access = access or VK_ACCESS_SHADER_READ_BIT
            }
            barrier(
                cmd,
                s,
                VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                readers,
                VK_ACCESS_MEMORY_READ_BIT or VK_ACCESS_MEMORY_WRITE_BIT,
                access,
            )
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

    class VulkanFailure : IllegalStateException {
        @JvmField val result: Int

        constructor(result: Int, operation: String) : super(operation + ": " + result) {
            this.result = result
        }
    }

    fun hasOpticalMotion(): Boolean = TransportSettings.OPTICAL_MOTION && guide.size > 5

    /** Borrowed image handles. Valid until this renderer is closed. */
    @JvmRecord data class Attachment(val view: Long, val image: Long, val format: Int)

    fun binding(i: Int): Attachment {
        val g = guide[i]
        return Attachment(g!!.view, g.image, g.format)
    }

    fun waitIdle() {
        check(vkDeviceWaitIdle(device), "wait for native renderer")
    }

    private fun releaseHandlesAfter(checkpoint: Int) {
        while (handles.size > checkpoint) {
            handles.removeLast().run()
        }
    }

    override fun close() {
        releaseHandlesAfter(0)
        for (handle in memoryHandles) {
            vkFreeMemory(device, handle, null)
        }
        memoryHandles.clear()
    }

    companion object {
        private val PROBE_BYTES: Int = 3 * 144 * 8 * 4

        private fun vector(b: ByteBuffer, v: Vector3fc, w: Float) {
            b.putFloat(v.x()).putFloat(v.y()).putFloat(v.z()).putFloat(w)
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
            if (result != VK_SUCCESS) throw VulkanFailure(result, msg)
        }
    }
}
