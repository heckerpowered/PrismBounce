package prism.primary

import java.nio.*
import java.util.*
import org.lwjgl.system.*
import org.lwjgl.vulkan.*
import org.lwjgl.vulkan.EXTOpacityMicromap.*
import org.lwjgl.vulkan.KHRAccelerationStructure.*
import org.lwjgl.vulkan.KHROpacityMicromap.*
import org.lwjgl.vulkan.NVClusterAccelerationStructure.*
import org.lwjgl.vulkan.NVPartitionedAccelerationStructure.*
import org.lwjgl.vulkan.VK10.*
import org.lwjgl.vulkan.VK12.*
import prism.primary.PrimaryCompute.Companion.check

/**
 * Builds opaque and alpha-aware BLAS per spatial section and an instance TLAS on the render queue.
 */
class HardwareScene : AutoCloseable {
    @JvmRecord
    private data class Buffer(
        val handle: Long,
        val memory: Long,
        val size: Long,
        val address: Long,
        val allocated: Long,
    )

    @JvmRecord
    private data class Acceleration(
        val handle: Long,
        val address: Long,
        val storage: Buffer,
        val scratchBytes: Long,
    )

    @JvmRecord
    private data class Section(
        val x: Int,
        val y: Int,
        val z: Int,
        val opaque: Boolean,
        val glass: Boolean,
    ) {
        // A glass-only query can skip every opaque instance.
        fun mask(): Int = if (glass) 4 else (if (opaque) 1 else 2)
    }

    @JvmRecord
    private data class Batch(
        val first: Int,
        val vertices: Int,
        val mapped: Int,
        val acceleration: Acceleration?,
        val section: Section,
    ) {
        fun withStructure(replacement: Acceleration): Batch =
            Batch(first, vertices, mapped, replacement, section)
    }

    @JvmRecord private data class Partition(val x: Int, val z: Int)

    @JvmRecord private data class Span(val first: Int, val count: Int)

    private val device: VkDevice
    private val buffers: MutableList<Buffer> = ArrayList<HardwareScene.Buffer>()
    private val structures: MutableList<Acceleration> = ArrayList<HardwareScene.Acceleration>()
    private val batches: MutableList<Batch> = ArrayList<HardwareScene.Batch>()
    private val vertices: Buffer
    private val remap: Buffer
    private var instances: Buffer? = null
    private var scratch: Buffer? = null
    private var top: Acceleration? = null
    private val clustered: Boolean
    private val partitioned: Boolean
    private lateinit var partitionedTop: Buffer
    private lateinit var partitionedInstances: Buffer
    private lateinit var partitionedCommand: Buffer
    private lateinit var partitionedCommandCount: Buffer
    private var partitionCount: Int = 0
    private var maxPartitionInstances: Int = 0
    private lateinit var clusterIndices: Buffer
    private lateinit var clusterArgs: Buffer
    private lateinit var clusterRefs: Buffer
    private lateinit var clusterStorage: Buffer
    private lateinit var clusterBottomArgs: Buffer
    private lateinit var clusterBottomRefs: Buffer
    private lateinit var clusterBottomStorage: Buffer
    private lateinit var clusterCountBuffer: Buffer
    private lateinit var clusterBottomCountBuffer: Buffer
    private var clusterScratchAlignment: Int = 0
    private var clusterStorageAlignment: Int = 0
    private var clusterBottomStorageAlignment: Int = 0
    private var clusterCount: Int = 0
    private var clusterCapacity: Int = 0
    private var maxClustersPerBottom: Int = 0
    private var totalClusterTriangles: Int = 0
    private var scratchAddress: Long = 0L
    private var recorded: Boolean = false
    private val copyBudget: Long =
        Math.max(1, Integer.getInteger("prism.rt.compactMiB", 64)) * 1048576L

    private enum class Compaction {
        DISABLED,
        BUILD,
        AWAIT_SIZES,
        COPY,
        COPY_RECORDED,
        AWAIT_COPY,
        DONE,
    }

    private var compaction: Compaction = Compaction.DISABLED
    private var sizeQueries: Long = 0L
    private var compactSizes: LongArray? = null
    private var nextCopy: Int = 0
    private var releaseInputsPending: Boolean = false
    private val retired: MutableSet<Acceleration> = HashSet<HardwareScene.Acceleration>()
    private var opacityIndices: Buffer? = null
    private var microData: Buffer? = null
    private var microLayout: Buffer? = null
    private var opacityMicromap: Acceleration? = null
    private var extMicromap: Long = 0L
    private var microCount: Int = 0
    private var microLevel: Int = 0
    private var microBlockBytes: Int = 0
    private var microDataAddress: Long = 0L

    constructor(device: VkDevice, map: IntArray, rays: NativeRayData, variants: RayVariants) {
        this.device = device
        this.clustered = variants.clustered
        this.partitioned = variants.partitioned
        try {
            MemoryStack.stackPush().use { s ->
                if (map[2] != 0x314d4250) throw IllegalArgumentException("Expected PBM1 input")
                val triangleCount = map[4]
                val triangleOffset = Math.addExact(6, Math.multiplyExact(10, map[3]))
                if (
                    triangleCount < 1 ||
                        triangleCount >= (1 shl 24) ||
                        triangleOffset + triangleCount.toLong() * 16 > 2L + map[0]
                )
                    throw IllegalArgumentException("Invalid PBM1 size or 24-bit instance index")
                val owners = rays.owners()
                val groups = LinkedHashMap<Section, MutableList<Int>>()
                if (owners.remaining() != 3 * triangleCount)
                    throw IllegalArgumentException("Section ownership does not match PBM1")
                val table = owners.duplicate()
                for (i in 0 until triangleCount) {
                    val material = map[triangleOffset + 16 * i + 15]
                    val descriptor = 2 + map[0] + 4 + 8 * material
                    val opaque = map[descriptor + 3] == 0 && map[descriptor + 7] == 0
                    val key =
                        Section(
                            table.get(),
                            table.get(),
                            table.get(),
                            opaque,
                            map[descriptor + 7] != 0,
                        )
                    groups.computeIfAbsent(key, { ignored -> ArrayList<Int>() }).add(i)
                }
                val props =
                    VkPhysicalDeviceAccelerationStructurePropertiesKHR.calloc(s).`sType$Default`()
                VK11.vkGetPhysicalDeviceProperties2(
                    device.getPhysicalDevice(),
                    VkPhysicalDeviceProperties2.calloc(s).`sType$Default`().pNext(props.address()),
                )
                if (groups.size > props.maxInstanceCount())
                    throw IllegalArgumentException("Too many TLAS instances")
                if (RayVariants.compact() && !clustered && !partitioned) {
                    val out = s.mallocLong(1)
                    check(
                        vkCreateQueryPool(
                            device,
                            VkQueryPoolCreateInfo.calloc(s)
                                .`sType$Default`()
                                .queryType(VK_QUERY_TYPE_ACCELERATION_STRUCTURE_COMPACTED_SIZE_KHR)
                                .queryCount(groups.size),
                            null,
                            out,
                        ),
                        "BLAS size query pool",
                    )
                    sizeQueries = out.get(0)
                    compaction = Compaction.BUILD
                }
                val input =
                    VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT_KHR or
                        VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT
                vertices = buffer(s, 36L * triangleCount, input, true)
                remap =
                    buffer(
                        s,
                        4L * triangleCount,
                        VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
                        MemoryPlacement.MAPPED_SCENE,
                    )
                instances =
                    buffer(
                        s,
                        VkAccelerationStructureInstanceKHR.SIZEOF.toLong() * groups.size,
                        input or
                            (if (clustered || sizeQueries != 0L) VK_BUFFER_USAGE_TRANSFER_DST_BIT
                            else 0),
                        true,
                    )
                var biggest = 0L
                // An EXT BLAS needs the count of non-special indices, including
                // repeated references, rather than the number of distinct maps.
                val mappedCounts = HashMap<Section, Int>()
                if (rays.opacity() != null && !clustered) {
                    biggest =
                        prepareMicromap(
                            s,
                            triangleCount,
                            input,
                            rays.opacity(),
                            groups,
                            mappedCounts,
                        )
                }
                biggest =
                    Math.max(
                        biggest,
                        prepareBatches(groups, mappedCounts, props.maxPrimitiveCount()),
                    )
                var batchIndex = 0
                MemoryStack.stackPush().use { maps ->
                    val xyz = map(maps, vertices)
                    try {
                        val ids = map(maps, remap)
                        try {
                            val data = map(maps, instances!!)
                            try {
                                var instance =
                                    VkAccelerationStructureInstanceKHR.create(
                                        MemoryUtil.memAddress(data)
                                    )
                                for (entry in groups.entries) {
                                    val section = entry.key
                                    val indices = entry.value
                                    val batch = batches.get(batchIndex++)
                                    for (id in indices) {
                                        val p = triangleOffset + 16 * id
                                        // Binding 10 reserves the low 24 bits for the PBM1
                                        // triangle.
                                        // Scene ReSTIR can reject non-cutouts without loading
                                        // vertices.
                                        val descriptor = 2 + map[0] + 4 + 8 * map[p + 15]
                                        val alpha = map[descriptor + 3]
                                        val layer = if (alpha == 0 || alpha == 1) alpha else 2
                                        val optics = if (section.glass) 1 shl 26 else 0
                                        ids.putInt(id or (layer shl 24) or optics)
                                        for (v in 0 until 3) {
                                            xyz.putFloat(
                                                java.lang.Float.intBitsToFloat(map[p + 3 * v]) -
                                                    16f * section.x
                                            )
                                            xyz.putFloat(
                                                java.lang.Float.intBitsToFloat(map[p + 3 * v + 1]) -
                                                    16f * section.y
                                            )
                                            xyz.putFloat(
                                                java.lang.Float.intBitsToFloat(map[p + 3 * v + 2]) -
                                                    16f * section.z
                                            )
                                        }
                                    }
                                    val tr = instance.transform()
                                    for (i in 0 until 12) {
                                        tr.matrix(i, 0f)
                                    }
                                    tr.matrix(0, 1f).matrix(5, 1f).matrix(10, 1f)
                                    tr.matrix(3, 16f * section.x)
                                        .matrix(7, 16f * section.y)
                                        .matrix(11, 16f * section.z)
                                    instance
                                        .instanceCustomIndex(batch.first)
                                        .mask(section.mask())
                                        .instanceShaderBindingTableRecordOffset(0)
                                        .flags(
                                            VK_GEOMETRY_INSTANCE_TRIANGLE_FACING_CULL_DISABLE_BIT_KHR or
                                                (if (section.opaque)
                                                    VK_GEOMETRY_INSTANCE_FORCE_OPAQUE_BIT_KHR
                                                else 0)
                                        )
                                        .accelerationStructureReference(
                                            if (batch.acceleration == null) 0L
                                            else batch.acceleration.address
                                        )
                                    data.position(
                                        data.position() + VkAccelerationStructureInstanceKHR.SIZEOF
                                    )
                                    if (data.hasRemaining()) {
                                        instance =
                                            VkAccelerationStructureInstanceKHR.create(
                                                MemoryUtil.memAddress(data)
                                            )
                                    }
                                }
                            } finally {
                                vkUnmapMemory(device, instances!!.memory)
                            }
                        } finally {
                            vkUnmapMemory(device, remap.memory)
                        }
                    } finally {
                        vkUnmapMemory(device, vertices.memory)
                    }
                }
                if (clustered) {
                    biggest = Math.max(biggest, prepareClusters(s, triangleCount, input))
                }
                var topScratch: Long
                if (partitioned) {
                    topScratch = preparePartitionedTop(s, input)
                } else {
                    top = create(s, instanceGeometry(s), batches.size, true)
                    topScratch = top!!.scratchBytes
                }
                val alignment =
                    Math.max(
                        props.minAccelerationStructureScratchOffsetAlignment(),
                        clusterScratchAlignment,
                    )
                scratch =
                    buffer(
                        s,
                        Math.max(biggest, topScratch) + alignment - 1L,
                        VK_BUFFER_USAGE_STORAGE_BUFFER_BIT or
                            VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT,
                        false,
                    )
                scratchAddress = align(scratch!!.address, alignment)
                System.out.printf(
                    "PRISM_RT_PREPARED BLAS=%d TLAS=1 triangles=%d scratchBytes=%d allocationsBytes=%d ASBytes=%d%n",
                    batches.size,
                    triangleCount,
                    scratch!!.size,
                    buffers.stream().mapToLong(Buffer::allocated).sum(),
                    structures
                        .stream()
                        .map(Acceleration::storage)
                        .distinct()
                        .mapToLong(Buffer::allocated)
                        .sum(),
                )
            }
        } catch (e: Throwable) {
            if (e !is RuntimeException && e !is Error) throw e
            close()
            throw e
        }
    }

    private fun splitBatch(batch: Batch): MutableList<Span> {
        val spans = ArrayList<Span>()
        var i = 0
        while (i < batch.vertices) {
            spans.add(Span(batch.first + i, Math.min(clusterCapacity, batch.vertices - i)))
            i += clusterCapacity
        }
        return spans
    }

    private fun writeCluster(
        item: VkClusterAccelerationStructureBuildTriangleClusterInfoNV,
        span: Span,
    ) {
        item
            .clusterID(span.first)
            .clusterFlags(0)
            .triangleCount(span.count)
            .vertexCount(3 * span.count)
            .positionTruncateBitCount(0)
            .indexType(VK_CLUSTER_ACCELERATION_STRUCTURE_INDEX_FORMAT_8BIT_NV)
            .indexBufferStride(1)
            .vertexBufferStride(12)
            .indexBuffer(clusterIndices.address)
            .vertexBuffer(vertices.address + 36L * span.first)
    }

    private fun indirectBuffer(s: MemoryStack, size: Long, input: Int, host: Boolean): Buffer =
        buffer(
            s,
            size,
            (input or VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT) or VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
            host,
        )

    private fun integerBuffer(s: MemoryStack, v: Int, input: Int): Buffer {
        val buffer = indirectBuffer(s, 4L, input, true)
        val ptr = map(s, buffer)
        try {
            ptr.putInt(v)
        } finally {
            vkUnmapMemory(device, buffer.memory)
        }
        return buffer
    }

    private fun prepareClusters(s: MemoryStack, triangles: Int, input: Int): Long {
        val cap = device.getCapabilities()
        if (
            !cap.VK_NV_cluster_acceleration_structure ||
                cap.vkGetClusterAccelerationStructureBuildSizesNV == 0L ||
                cap.vkCmdBuildClusterAccelerationStructureIndirectNV == 0L
        )
            throw IllegalStateException("CLAS not enabled on game logical device")
        val physical =
            VkPhysicalDeviceClusterAccelerationStructurePropertiesNV.calloc(s).`sType$Default`()
        VK11.vkGetPhysicalDeviceProperties2(
            device.getPhysicalDevice(),
            VkPhysicalDeviceProperties2.calloc(s).`sType$Default`().pNext(physical.address()),
        )
        val limits = physical
        clusterCapacity =
            Math.min(
                64,
                Math.min(limits.maxTrianglesPerCluster(), limits.maxVerticesPerCluster() / 3),
            )
        if (clusterCapacity <= 0) throw IllegalStateException("Invalid cluster limits")
        clusterScratchAlignment = limits.clusterScratchByteAlignment()
        clusterStorageAlignment = limits.clusterByteAlignment()
        clusterBottomStorageAlignment = limits.clusterBottomLevelByteAlignment()
        for (batch in batches) {
            val slots = (batch.vertices + clusterCapacity - 1) / clusterCapacity
            clusterCount = Math.addExact(clusterCount, slots)
            maxClustersPerBottom = Math.max(maxClustersPerBottom, slots)
        }
        totalClusterTriangles = triangles
        clusterIndices = indirectBuffer(s, 3L * clusterCapacity, input, true)
        clusterArgs =
            indirectBuffer(
                s,
                clusterCount.toLong() *
                    VkClusterAccelerationStructureBuildTriangleClusterInfoNV.SIZEOF,
                input,
                true,
            )
        clusterBottomArgs =
            indirectBuffer(
                s,
                batches.size.toLong() *
                    VkClusterAccelerationStructureBuildClustersBottomLevelInfoNV.SIZEOF,
                input,
                true,
            )
        clusterCountBuffer = integerBuffer(s, clusterCount, input)
        clusterBottomCountBuffer = integerBuffer(s, batches.size, input)
        clusterRefs = indirectBuffer(s, 8L * clusterCount, input, false)
        clusterBottomRefs =
            indirectBuffer(s, 8L * batches.size, input or VK_BUFFER_USAGE_TRANSFER_SRC_BIT, false)
        val indices = map(s, clusterIndices)
        try {
            for (i in 0 until 3 * clusterCapacity) {
                indices.put(i.toByte())
            }
        } finally {
            vkUnmapMemory(device, clusterIndices.memory)
        }
        val clusterBytes = map(s, clusterArgs)
        try {
            val blasBytes = map(s, clusterBottomArgs)
            try {
                MemoryUtil.memSet(
                    MemoryUtil.memAddress(clusterBytes),
                    0,
                    (clusterBytes.remaining()).toLong(),
                )
                MemoryUtil.memSet(
                    MemoryUtil.memAddress(blasBytes),
                    0,
                    (blasBytes.remaining()).toLong(),
                )
                val items =
                    VkClusterAccelerationStructureBuildTriangleClusterInfoNV.create(
                        MemoryUtil.memAddress(clusterBytes),
                        clusterCount,
                    )
                val bottoms =
                    VkClusterAccelerationStructureBuildClustersBottomLevelInfoNV.create(
                        MemoryUtil.memAddress(blasBytes),
                        batches.size,
                    )
                var ordinal = 0
                for (b in 0 until batches.size) {
                    val batch = batches.get(b)
                    val firstCluster = ordinal
                    for (span in splitBatch(batch)) {
                        writeCluster(items.get(ordinal++), span)
                    }
                    bottoms
                        .get(b)
                        .clusterReferencesCount(ordinal - firstCluster)
                        .clusterReferencesStride(8)
                        .clusterReferences(clusterRefs.address + 8L * firstCluster)
                }
            } finally {
                vkUnmapMemory(device, clusterBottomArgs.memory)
            }
        } finally {
            vkUnmapMemory(device, clusterArgs.memory)
        }
        val cs = VkAccelerationStructureBuildSizesInfoKHR.calloc(s).`sType$Default`()
        val bs = VkAccelerationStructureBuildSizesInfoKHR.calloc(s).`sType$Default`()
        vkGetClusterAccelerationStructureBuildSizesNV(device, clusterInput(s, false), cs)
        vkGetClusterAccelerationStructureBuildSizesNV(device, clusterInput(s, true), bs)
        val data =
            VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_STORAGE_BIT_KHR or
                VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT
        clusterStorage =
            buffer(s, cs.accelerationStructureSize() + clusterStorageAlignment - 1L, data, false)
        clusterBottomStorage =
            buffer(
                s,
                bs.accelerationStructureSize() + clusterBottomStorageAlignment - 1L,
                data,
                false,
            )
        System.out.printf(
            "PRISM_CLAS_PREPARED clusters=%d bottoms=%d capacity=%d CLASBytes=%d BLASBytes=%d%n",
            clusterCount,
            batches.size,
            clusterCapacity,
            cs.accelerationStructureSize(),
            bs.accelerationStructureSize(),
        )
        return Math.max(cs.buildScratchSize(), bs.buildScratchSize())
    }

    private fun clusterInput(
        s: MemoryStack,
        bottoms: Boolean,
    ): VkClusterAccelerationStructureInputInfoNV {
        val info =
            VkClusterAccelerationStructureInputInfoNV.calloc(s)
                .`sType$Default`()
                .maxAccelerationStructureCount(if (bottoms) batches.size else clusterCount)
                .flags(VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR)
                .opType(
                    if (bottoms)
                        VK_CLUSTER_ACCELERATION_STRUCTURE_OP_TYPE_BUILD_CLUSTERS_BOTTOM_LEVEL_NV
                    else VK_CLUSTER_ACCELERATION_STRUCTURE_OP_TYPE_BUILD_TRIANGLE_CLUSTER_NV
                )
                .opMode(VK_CLUSTER_ACCELERATION_STRUCTURE_OP_MODE_IMPLICIT_DESTINATIONS_NV)
        if (bottoms) {
            info
                .opInput()
                .pClustersBottomLevel(
                    VkClusterAccelerationStructureClustersBottomLevelInputNV.calloc(s)
                        .`sType$Default`()
                        .maxTotalClusterCount(clusterCount)
                        .maxClusterCountPerAccelerationStructure(maxClustersPerBottom)
                )
        } else {
            info
                .opInput()
                .pTriangleClusters(
                    VkClusterAccelerationStructureTriangleClusterInputNV.calloc(s)
                        .`sType$Default`()
                        .vertexFormat(VK_FORMAT_R32G32B32_SFLOAT)
                        .maxGeometryIndexValue(0)
                        .maxClusterUniqueGeometryCount(1)
                        .maxClusterTriangleCount(clusterCapacity)
                        .maxClusterVertexCount(3 * clusterCapacity)
                        .maxTotalTriangleCount(totalClusterTriangles)
                        .maxTotalVertexCount(3 * totalClusterTriangles)
                        .minPositionTruncateBitCount(0)
                )
        }
        return info
    }

    private fun recordClusters(cmd: VkCommandBuffer, s: MemoryStack, bottom: Boolean) {
        val source = if (bottom) clusterBottomArgs else clusterArgs
        val target = if (bottom) clusterBottomRefs else clusterRefs
        val data = if (bottom) clusterBottomStorage else clusterStorage
        val count = if (bottom) clusterBottomCountBuffer else clusterCountBuffer
        val sourceStride =
            if (bottom) VkClusterAccelerationStructureBuildClustersBottomLevelInfoNV.SIZEOF
            else VkClusterAccelerationStructureBuildTriangleClusterInfoNV.SIZEOF
        val alignment = if (bottom) clusterBottomStorageAlignment else clusterStorageAlignment
        val command =
            VkClusterAccelerationStructureCommandsInfoNV.calloc(s)
                .`sType$Default`()
                .input(clusterInput(s, bottom))
                .dstImplicitData(align(data.address, alignment))
                .scratchData(scratchAddress)
                .srcInfosCount(count.address)
        command.srcInfosArray().set(source.address, sourceStride.toLong(), source.size)
        command.dstAddressesArray().set(target.address, 8L, target.size)
        vkCmdBuildClusterAccelerationStructureIndirectNV(cmd, command)
    }

    private fun preparePartitionedTop(s: MemoryStack, input: Int): Long {
        val physical =
            VkPhysicalDevicePartitionedAccelerationStructurePropertiesNV.calloc(s).`sType$Default`()
        VK11.vkGetPhysicalDeviceProperties2(
            device.getPhysicalDevice(),
            VkPhysicalDeviceProperties2.calloc(s).`sType$Default`().pNext(physical.address()),
        )
        val partitions = LinkedHashMap<Partition, Int>()
        val perPartition = HashMap<Partition, Int>()
        for (batch in batches) {
            val key =
                Partition(Math.floorDiv(batch.section.x, 4), Math.floorDiv(batch.section.z, 4))
            partitions.computeIfAbsent(key, { ignored -> partitions.size })
            maxPartitionInstances =
                Math.max(
                    maxPartitionInstances,
                    perPartition.merge(key, 1, java.lang.Integer::sum)!!,
                )
        }
        partitionCount = partitions.size
        if (partitionCount > physical.maxPartitionCount())
            throw IllegalArgumentException("Too many PTLAS partitions")
        partitionedInstances =
            buffer(
                s,
                batches.size.toLong() *
                    VkPartitionedAccelerationStructureWriteInstanceDataNV.SIZEOF,
                input or (if (clustered) VK_BUFFER_USAGE_TRANSFER_DST_BIT else 0),
                true,
            )
        partitionedCommand =
            buffer(
                s,
                VkBuildPartitionedAccelerationStructureIndirectCommandNV.SIZEOF.toLong(),
                input or VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT,
                true,
            )
        partitionedCommandCount = buffer(s, 4L, input or VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT, true)
        val target = map(s, partitionedInstances)
        try {
            val instances =
                VkPartitionedAccelerationStructureWriteInstanceDataNV.create(
                    MemoryUtil.memAddress(target),
                    batches.size,
                )
            for (i in 0 until batches.size) {
                val batch = batches.get(i)
                val section = batch.section
                val dst = instances.get(i)
                val matrix = dst.transform()
                for (c in 0 until 12) {
                    matrix.matrix(c, 0f)
                }
                matrix
                    .matrix(0, 1f)
                    .matrix(5, 1f)
                    .matrix(10, 1f)
                    .matrix(3, 16f * section.x)
                    .matrix(7, 16f * section.y)
                    .matrix(11, 16f * section.z)
                val key = Partition(Math.floorDiv(section.x, 4), Math.floorDiv(section.z, 4))
                dst.instanceID(batch.first)
                    .instanceMask(section.mask())
                    .instanceContributionToHitGroupIndex(0)
                    .instanceFlags(
                        VK_PARTITIONED_ACCELERATION_STRUCTURE_INSTANCE_FLAG_TRIANGLE_FACING_CULL_DISABLE_BIT_NV or
                            (if (section.opaque)
                                VK_PARTITIONED_ACCELERATION_STRUCTURE_INSTANCE_FLAG_FORCE_OPAQUE_BIT_NV
                            else 0)
                    )
                    .instanceIndex(i)
                    .partitionIndex(partitions.get(key)!!)
                    .accelerationStructure(
                        if (batch.acceleration == null) 0L else batch.acceleration.address
                    )
            }
        } finally {
            vkUnmapMemory(device, partitionedInstances.memory)
        }
        val commandBytes = map(s, partitionedCommand)
        try {
            val command =
                VkBuildPartitionedAccelerationStructureIndirectCommandNV.create(
                    MemoryUtil.memAddress(commandBytes)
                )
            command
                .opType(VK_PARTITIONED_ACCELERATION_STRUCTURE_OP_TYPE_WRITE_INSTANCE_NV)
                .argCount(batches.size)
            command
                .argData()
                .startAddress(partitionedInstances.address)
                .strideInBytes(
                    VkPartitionedAccelerationStructureWriteInstanceDataNV.SIZEOF.toLong()
                )
        } finally {
            vkUnmapMemory(device, partitionedCommand.memory)
        }
        val count = map(s, partitionedCommandCount)
        try {
            count.putInt(1)
        } finally {
            vkUnmapMemory(device, partitionedCommandCount.memory)
        }
        val sizes = VkAccelerationStructureBuildSizesInfoKHR.calloc(s).`sType$Default`()
        vkGetPartitionedAccelerationStructuresBuildSizesNV(device, partitionedInput(s), sizes)
        partitionedTop =
            buffer(
                s,
                sizes.accelerationStructureSize(),
                VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_STORAGE_BIT_KHR or
                    VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT,
                false,
            )
        System.out.printf(
            "PRISM_PTLAS_PREPARED partitions=%d maxPerPartition=%d instances=%d bytes=%d%n",
            partitionCount,
            maxPartitionInstances,
            batches.size,
            sizes.accelerationStructureSize(),
        )
        return sizes.buildScratchSize()
    }

    private fun partitionedInput(
        s: MemoryStack
    ): VkPartitionedAccelerationStructureInstancesInputNV =
        VkPartitionedAccelerationStructureInstancesInputNV.calloc(s)
            .`sType$Default`()
            .flags(VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR)
            .instanceCount(batches.size)
            .partitionCount(partitionCount)
            .maxInstancePerPartitionCount(maxPartitionInstances)
            .maxInstanceInGlobalPartitionCount(0)

    private fun map(s: MemoryStack, buffer: Buffer): ByteBuffer {
        val ptr = s.mallocPointer(1)
        check(vkMapMemory(device, buffer.memory, 0L, buffer.size, 0, ptr), "AS input map")
        return MemoryUtil.memByteBuffer(ptr.get(0), Math.toIntExact(buffer.size))
            .order(ByteOrder.nativeOrder())
    }

    private fun buffer(s: MemoryStack, size: Long, usage: Int, host: Boolean): Buffer =
        buffer(s, size, usage, if (host) MemoryPlacement.HOST else MemoryPlacement.DEVICE)

    private fun buffer(s: MemoryStack, size: Long, usage: Int, placement: MemoryPlacement): Buffer {
        val out = s.mallocLong(1)
        check(
            vkCreateBuffer(
                device,
                VkBufferCreateInfo.calloc(s)
                    .`sType$Default`()
                    .size(size)
                    .usage(usage)
                    .sharingMode(VK_SHARING_MODE_EXCLUSIVE),
                null,
                out,
            ),
            "AS buffer",
        )
        val handle = out.get(0)
        var memory = 0L
        try {
            val req = VkMemoryRequirements.calloc(s)
            vkGetBufferMemoryRequirements(device, handle, req)
            val addressable = (usage and VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT) != 0
            val info = VkMemoryAllocateInfo.calloc(s).`sType$Default`()

            if (addressable) {
                info.pNext(
                    VkMemoryAllocateFlagsInfo.calloc(s)
                        .`sType$Default`()
                        .flags(VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT)
                        .address()
                )
            }
            memory = placement.allocate(device, s, req, info, "AS memory")
            check(vkBindBufferMemory(device, handle, memory, 0L), "AS bind")
            val address =
                if (addressable)
                    vkGetBufferDeviceAddress(
                        device,
                        VkBufferDeviceAddressInfo.calloc(s).`sType$Default`().buffer(handle),
                    )
                else 0L
            if (addressable && address == 0L)
                throw IllegalStateException("AS buffer has no device address")
            val buffer = Buffer(handle, memory, size, address, req.size())
            buffers.add(buffer)
            return buffer
        } catch (e: Throwable) {
            if (e !is RuntimeException && e !is Error) throw e
            vkDestroyBuffer(device, handle, null)
            if (memory != 0L) {
                vkFreeMemory(device, memory, null)
            }
            throw e
        }
    }

    fun khrMicromap(): Boolean = opacityMicromap != null

    fun hasMicromap(): Boolean = khrMicromap() || extMicromap != 0L

    private fun prepareMicromap(
        s: MemoryStack,
        triangleCount: Int,
        input: Int,
        opacity: ByteArray?,
        groups: MutableMap<Section, MutableList<Int>>,
        mappedCounts: MutableMap<Section, Int>,
    ): Long {
        val caps = device.getCapabilities()
        val ext = caps.VK_EXT_opacity_micromap && caps.vkCmdBuildMicromapsEXT != 0L
        var maxLevel: Int
        var maxMaps: Long
        if (ext) {
            val props = VkPhysicalDeviceOpacityMicromapPropertiesEXT.calloc(s).`sType$Default`()
            VK11.vkGetPhysicalDeviceProperties2(
                device.getPhysicalDevice(),
                VkPhysicalDeviceProperties2.calloc(s).`sType$Default`().pNext(props.address()),
            )
            maxLevel = props.maxOpacity4StateSubdivisionLevel()
            maxMaps = Integer.MAX_VALUE.toLong()
        } else if (caps.VK_KHR_opacity_micromap && caps.VK_KHR_device_address_commands) {
            val props = VkPhysicalDeviceOpacityMicromapPropertiesKHR.calloc(s).`sType$Default`()
            VK11.vkGetPhysicalDeviceProperties2(
                device.getPhysicalDevice(),
                VkPhysicalDeviceProperties2.calloc(s).`sType$Default`().pNext(props.address()),
            )
            maxLevel = props.maxOpacity4StateSubdivisionLevel()
            maxMaps = props.maxMicromapTriangles()
        } else {
            System.out.println("PRISM_OMM_DISABLED reason=missing device features")
            return 0L
        }
        // NativeRayData has checked the header, digest, dimensions and indices.
        val blob = ByteBuffer.wrap(opacity).order(ByteOrder.LITTLE_ENDIAN)
        microLevel = blob.getInt(8)
        microCount = blob.getInt(12)
        val layoutBytes = microCount.toLong() * VkMicromapTriangleKHR.SIZEOF
        if (microLevel > maxLevel || microCount > maxMaps || layoutBytes > Integer.MAX_VALUE) {
            System.out.printf(
                "PRISM_OMM_DISABLED level=%d maxLevel=%d maps=%d maxMaps=%d%n",
                microLevel,
                maxLevel,
                microCount,
                maxMaps,
            )
            return 0L
        }
        val baked = blob.slice(16, 4 * triangleCount).order(ByteOrder.LITTLE_ENDIAN).asIntBuffer()
        blob.position(16 + 4 * triangleCount)
        microBlockBytes = (1 shl (2 * microLevel)) / 4
        opacityIndices = buffer(s, 4L * triangleCount, input, true)
        val indices = map(s, opacityIndices!!)
        try {
            for (entry in groups.entries) {
                var mapped = 0
                for (id in entry.value) {
                    // Optical sidecars can change a solid or cutout's shadow policy.
                    val index =
                        if (entry.key.glass)
                            VK_OPACITY_MICROMAP_SPECIAL_INDEX_FULLY_UNKNOWN_OPAQUE_EXT
                        else baked.get(id)
                    indices.putInt(index)
                    if (index >= 0) {
                        mapped++
                    }
                }
                mappedCounts.put(entry.key, mapped)
            }
        } finally {
            vkUnmapMemory(device, opacityIndices!!.memory)
        }
        val microInput =
            if (ext)
                (VK_BUFFER_USAGE_MICROMAP_BUILD_INPUT_READ_ONLY_BIT_EXT or
                    VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT)
            else input
        val payloadBytes = blob.remaining()
        microData = buffer(s, (Math.addExact(payloadBytes, 255)).toLong(), microInput, true)
        microDataAddress = align(microData!!.address, 256)
        microLayout = buffer(s, layoutBytes, microInput, true)
        val payload = map(s, microData!!)
        try {
            payload.position((microDataAddress - microData!!.address).toInt())
            payload.put(blob)
        } finally {
            vkUnmapMemory(device, microData!!.memory)
        }
        val descriptorBytes = map(s, microLayout!!)
        try {
            // Both APIs use a uint32 byte offset and two uint16 fields.
            val desc =
                VkMicromapTriangleKHR.create(MemoryUtil.memAddress(descriptorBytes), microCount)
            for (i in 0 until microCount) {
                desc
                    .get(i)
                    .dataOffset(i * microBlockBytes)
                    .subdivisionLevel(microLevel.toShort())
                    .format(VK_OPACITY_MICROMAP_FORMAT_4_STATE_KHR.toShort())
            }
        } finally {
            vkUnmapMemory(device, microLayout!!.memory)
        }
        var bytes: Long
        if (ext) {
            val sizes = VkMicromapBuildSizesInfoEXT.calloc(s).`sType$Default`()
            vkGetMicromapBuildSizesEXT(
                device,
                VK_ACCELERATION_STRUCTURE_BUILD_TYPE_DEVICE_KHR,
                extBuild(s).get(0),
                sizes,
            )
            val storage =
                buffer(s, sizes.micromapSize(), VK_BUFFER_USAGE_MICROMAP_STORAGE_BIT_EXT, false)
            val out = s.mallocLong(1)
            check(
                vkCreateMicromapEXT(
                    device,
                    VkMicromapCreateInfoEXT.calloc(s)
                        .`sType$Default`()
                        .type(VK_MICROMAP_TYPE_OPACITY_MICROMAP_EXT)
                        .buffer(storage.handle)
                        .size(storage.size),
                    null,
                    out,
                ),
                "create EXT micromap",
            )
            extMicromap = out.get(0)
            bytes = sizes.buildScratchSize()
        } else {
            opacityMicromap = create(s, microGeometry(s), microCount, false)
            bytes = opacityMicromap!!.scratchBytes
        }
        System.out.printf(
            "PRISM_RT_OPACITY_MICROMAP api=%s level=%d maps=%d payload=%d%n",
            if (ext) "EXT" else "KHR",
            microLevel,
            microCount,
            payloadBytes,
        )
        return bytes
    }

    private fun extUsage(s: MemoryStack, count: Int): VkMicromapUsageEXT.Buffer {
        val usage = VkMicromapUsageEXT.calloc(1, s)
        usage
            .get(0)
            .count(count)
            .subdivisionLevel(microLevel)
            .format(VK_OPACITY_MICROMAP_FORMAT_4_STATE_EXT)
        return usage
    }

    private fun extBuild(s: MemoryStack): VkMicromapBuildInfoEXT.Buffer {
        val build = VkMicromapBuildInfoEXT.calloc(1, s)
        val info =
            build
                .get(0)
                .`sType$Default`()
                .type(VK_MICROMAP_TYPE_OPACITY_MICROMAP_EXT)
                .mode(VK_BUILD_MICROMAP_MODE_BUILD_EXT)
                .flags(VK_BUILD_MICROMAP_PREFER_FAST_TRACE_BIT_EXT)
                .usageCountsCount(1)
                .pUsageCounts(extUsage(s, microCount))
                .dstMicromap(extMicromap)
                .triangleArrayStride(VkMicromapTriangleEXT.SIZEOF.toLong())
        info.data().deviceAddress(microDataAddress)
        info.triangleArray().deviceAddress(microLayout!!.address)
        info.scratchData().deviceAddress(scratchAddress)
        return build
    }

    private fun microGeometry(s: MemoryStack): VkAccelerationStructureGeometryKHR.Buffer {
        val g = VkAccelerationStructureGeometryKHR.calloc(1, s)
        val usage = VkMicromapUsageKHR.calloc(1, s)
        usage
            .get(0)
            .count(microCount)
            .subdivisionLevel(microLevel)
            .format(VK_OPACITY_MICROMAP_FORMAT_4_STATE_KHR)
        val data =
            VkAccelerationStructureGeometryMicromapDataKHR.calloc(s)
                .`sType$Default`()
                .usageCountsCount(1)
                .pUsageCounts(usage)
                .data(microDataAddress)
                .triangleArray(microLayout!!.address)
                .triangleArrayStride(VkMicromapTriangleKHR.SIZEOF.toLong())
        g.get(0).`sType$Default`().geometryType(VK_GEOMETRY_TYPE_MICROMAP_KHR).pNext(data.address())
        return g
    }

    private fun triangles(
        s: MemoryStack,
        first: Int,
        count: Int,
        mapped: Int,
    ): VkAccelerationStructureGeometryKHR.Buffer {
        val g = VkAccelerationStructureGeometryKHR.calloc(1, s)
        g.get(0)
            .`sType$Default`()
            .geometryType(VK_GEOMETRY_TYPE_TRIANGLES_KHR)
            .geometry()
            .triangles()
            .`sType$Default`()
            .vertexFormat(VK_FORMAT_R32G32B32_SFLOAT)
            .vertexStride(12L)
            .maxVertex(3 * count - 1)
            .indexType(KHRAccelerationStructure.VK_INDEX_TYPE_NONE_KHR)
            .vertexData()
            .deviceAddress(vertices.address + 36L * first)
        if (extMicromap != 0L && mapped > 0) {
            val chain =
                VkAccelerationStructureTrianglesOpacityMicromapEXT.calloc(s)
                    .`sType$Default`()
                    .indexType(VK_INDEX_TYPE_UINT32)
                    .indexStride(4L)
                    .baseTriangle(0)
                    .micromap(extMicromap)
                    .usageCountsCount(1)
                    .pUsageCounts(extUsage(s, mapped))
            chain.indexBuffer().deviceAddress(opacityIndices!!.address + 4L * first)
            g.get(0).geometry().triangles().pNext(chain.address())
        } else if (opacityMicromap != null && mapped > 0) {
            val triangles = g.get(0).geometry().triangles()
            triangles.pNext(
                VkAccelerationStructureTrianglesOpacityMicromapKHR.calloc(s)
                    .`sType$Default`()
                    .indexType(VK_INDEX_TYPE_UINT32)
                    .indexBuffer(opacityIndices!!.address + 4L * first)
                    .indexStride(4L)
                    .baseTriangle(0)
                    .micromap(opacityMicromap!!.handle)
                    .address()
            )
        }
        return g
    }

    private fun instanceGeometry(s: MemoryStack): VkAccelerationStructureGeometryKHR.Buffer {
        val g = VkAccelerationStructureGeometryKHR.calloc(1, s)
        g.get(0)
            .`sType$Default`()
            .geometryType(VK_GEOMETRY_TYPE_INSTANCES_KHR)
            .geometry()
            .instances()
            .`sType$Default`()
            .arrayOfPointers(false)
            .data()
            .deviceAddress(instances!!.address)
        return g
    }

    private fun info(
        s: MemoryStack,
        g: VkAccelerationStructureGeometryKHR.Buffer,
        topLevel: Boolean,
    ): VkAccelerationStructureBuildGeometryInfoKHR =
        VkAccelerationStructureBuildGeometryInfoKHR.calloc(s)
            .`sType$Default`()
            .type(
                if (g.get(0).geometryType() == VK_GEOMETRY_TYPE_MICROMAP_KHR)
                    VK_ACCELERATION_STRUCTURE_TYPE_OPACITY_MICROMAP_KHR
                else
                    (if (topLevel) VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_KHR
                    else VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR)
            )
            .mode(VK_BUILD_ACCELERATION_STRUCTURE_MODE_BUILD_KHR)
            .flags(
                VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR or
                    (if (
                        sizeQueries != 0L &&
                            g.get(0).geometryType() == VK_GEOMETRY_TYPE_TRIANGLES_KHR
                    )
                        VK_BUILD_ACCELERATION_STRUCTURE_ALLOW_COMPACTION_BIT_KHR
                    else 0)
            )
            .geometryCount(g.remaining())
            .pGeometries(g)

    private fun buildSizes(
        s: MemoryStack,
        geometry: VkAccelerationStructureGeometryKHR.Buffer,
        count: Int,
        topLevel: Boolean,
    ): VkAccelerationStructureBuildSizesInfoKHR {
        val sizes = VkAccelerationStructureBuildSizesInfoKHR.calloc(s).`sType$Default`()
        vkGetAccelerationStructureBuildSizesKHR(
            device,
            VK_ACCELERATION_STRUCTURE_BUILD_TYPE_DEVICE_KHR,
            info(s, geometry, topLevel),
            s.ints(count),
            sizes,
        )
        return sizes
    }

    private fun create(
        s: MemoryStack,
        geometry: VkAccelerationStructureGeometryKHR.Buffer,
        count: Int,
        topLevel: Boolean,
    ): Acceleration {
        val sizes = buildSizes(s, geometry, count, topLevel)
        val type =
            if (topLevel) VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_KHR
            else VK_ACCELERATION_STRUCTURE_TYPE_OPACITY_MICROMAP_KHR
        val storage = buffer(s, sizes.accelerationStructureSize(), AS_STORAGE, false)
        val item = bindStructure(s, type, storage, 0L, storage.size, sizes.buildScratchSize())
        structures.add(item)
        return item
    }

    // A capture often has many more sections than a device permits separate
    // memory allocations. Store consecutive BLAS together at 256-byte offsets.
    private fun prepareBatches(
        groups: MutableMap<Section, MutableList<Int>>,
        mappedCounts: MutableMap<Section, Int>,
        maxTriangles: Long,
    ): Long {
        val sizes = LongArray(groups.size)
        var first = 0
        var largest = 0L
        for (entry in groups.entries) {
            val count = entry.value.size
            val mapped = mappedCounts.getOrDefault(entry.key, 0)
            if (count > maxTriangles) throw IllegalArgumentException("Too many BLAS triangles")
            if (!clustered) {
                MemoryStack.stackPush().use { s ->
                    val size = buildSizes(s, triangles(s, first, count, mapped), count, false)
                    sizes[batches.size] = size.accelerationStructureSize()
                    largest = Math.max(largest, size.buildScratchSize())
                }
            }
            batches.add(Batch(first, count, mapped, null, entry.key))
            first += count
        }
        if (clustered) return 0L
        val limit =
            if (compaction == Compaction.BUILD) Math.min(copyBudget, PAGE_BYTES) else PAGE_BYTES
        var start = 0
        while (start < sizes.size) {
            var end = start + 1
            var bytes = align(sizes[start], 256)
            while (end < sizes.size && bytes + align(sizes[end], 256) <= limit) {
                bytes += align(sizes[end++], 256)
            }
            val page = allocateBottomPage(start, end, bytes, sizes)
            for (i in start until end) {
                batches.set(i, batches.get(i).withStructure(page.get(i - start)))
            }
            start = end
        }
        return largest
    }

    private fun bindStructure(
        s: MemoryStack,
        type: Int,
        storage: Buffer,
        offset: Long,
        bytes: Long,
        scratchBytes: Long,
    ): Acceleration {
        val out = s.mallocLong(1)
        check(
            vkCreateAccelerationStructureKHR(
                device,
                VkAccelerationStructureCreateInfoKHR.calloc(s)
                    .`sType$Default`()
                    .type(type)
                    .buffer(storage.handle)
                    .offset(offset)
                    .size(bytes),
                null,
                out,
            ),
            "create AS",
        )
        val handle = out.get(0)
        try {
            val bottom = type == VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR
            val address =
                if (bottom)
                    vkGetAccelerationStructureDeviceAddressKHR(
                        device,
                        VkAccelerationStructureDeviceAddressInfoKHR.calloc(s)
                            .`sType$Default`()
                            .accelerationStructure(handle),
                    )
                else 0L
            if (bottom && address == 0L) throw IllegalStateException("BLAS has no address")
            return Acceleration(handle, address, storage, scratchBytes)
        } catch (failure: Throwable) {
            if (failure !is RuntimeException && failure !is Error) throw failure
            vkDestroyAccelerationStructureKHR(device, handle, null)
            throw failure
        }
    }

    private fun allocateBottomPage(
        first: Int,
        end: Int,
        bytes: Long,
        sizes: LongArray,
    ): MutableList<Acceleration> {
        val page = ArrayList<Acceleration>(end - first)
        var storage: Buffer
        MemoryStack.stackPush().use { s -> storage = buffer(s, bytes, AS_STORAGE, false) }
        var offset = 0L
        try {
            for (i in first until end) {
                MemoryStack.stackPush().use { s ->
                    page.add(
                        bindStructure(
                            s,
                            VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR,
                            storage,
                            offset,
                            sizes[i],
                            0L,
                        )
                    )
                    offset += align(sizes[i], 256)
                }
            }
        } catch (failure: Throwable) {
            if (failure !is RuntimeException && failure !is Error) throw failure
            // No copy commands have been recorded for this page yet.
            for (item in page) {
                vkDestroyAccelerationStructureKHR(device, item.handle, null)
            }
            releaseBuffer(storage)
            throw failure
        }
        structures.addAll(page)
        return page
    }

    private fun releaseBuffer(unused: Buffer?) {
        if (unused == null || !buffers.remove(unused)) return
        vkDestroyBuffer(device, unused.handle, null)
        vkFreeMemory(device, unused.memory, null)
    }

    fun clustered(): Boolean = clustered

    fun partitioned(): Boolean = partitioned

    fun descriptor(): Long = if (partitioned) partitionedTop.address else top!!.handle

    fun primitiveMap(): Long = remap.handle

    fun primitiveMapBytes(): Long = remap.size

    // The renderer schedules callbacks on the same fence as the frame's guide images.
    // A query can be read only after its reset and write have both executed.
    /** Attach reclamation and compaction transitions to the fence for the submitted frame. */
    fun afterSubmission(disposers: MutableList<Runnable>) {
        if (releaseInputsPending) {
            releaseInputsPending = false
            disposers.add(this::releaseBuildInputs)
        }
        if (compaction == Compaction.BUILD) {
            compaction = Compaction.AWAIT_SIZES
            disposers.add { compaction = Compaction.COPY }
        } else if (compaction == Compaction.COPY_RECORDED) {
            compaction = Compaction.AWAIT_COPY
            disposers.add(this::releaseUncompacted)
        }
    }

    private fun releaseBuildInputs() {
        // All future intersection and shading data come from the acceleration
        // structures, the primitive remap and the immutable PBM1/MTL1 buffer.
        releaseBuffer(vertices)
        releaseBuffer(microLayout)
        releaseBuffer(microData)
        releaseBuffer(opacityIndices)
        if (clustered) {
            releaseBuffer(clusterIndices)
            releaseBuffer(clusterArgs)
            releaseBuffer(clusterCountBuffer)
            releaseBuffer(clusterBottomArgs)
            releaseBuffer(clusterBottomCountBuffer)
            releaseBuffer(clusterRefs)
            releaseBuffer(clusterBottomRefs)
        }
        if (partitioned) {
            releaseBuffer(partitionedInstances)
            releaseBuffer(partitionedCommand)
            releaseBuffer(partitionedCommandCount)
        }
        if (compaction == Compaction.DISABLED) {
            releaseBuffer(instances)
            releaseBuffer(scratch)
        }
    }

    private fun releaseUncompacted() {
        val unused = HashSet<Buffer>()
        for (old in retired) {
            vkDestroyAccelerationStructureKHR(device, old.handle, null)
            unused.add(old.storage)
        }
        structures.removeAll(retired)
        for (b in unused) {
            releaseBuffer(b)
        }
        retired.clear()
        if (nextCopy < batches.size) {
            compaction = Compaction.COPY
            return
        }
        releaseBuffer(instances)
        releaseBuffer(scratch)
        compactSizes = null
        compaction = Compaction.DONE
    }

    private fun recordSizes(cmd: VkCommandBuffer, s: MemoryStack) {
        vkCmdResetQueryPool(cmd, sizeQueries, 0, batches.size)
        val handles = s.mallocLong(Math.min(batches.size, 128))
        var first = 0
        while (first < batches.size) {
            handles.clear()
            var i = first
            while (i < batches.size && handles.hasRemaining()) {
                handles.put(batches.get(i).acceleration!!.handle)
                i++
            }
            vkCmdWriteAccelerationStructuresPropertiesKHR(
                cmd,
                handles.flip(),
                VK_QUERY_TYPE_ACCELERATION_STRUCTURE_COMPACTED_SIZE_KHR,
                sizeQueries,
                first,
            )
            first += handles.capacity()
        }
    }

    private fun readCompactSizes() {
        val sizes = MemoryUtil.memAllocLong(batches.size)
        try {
            check(
                vkGetQueryPoolResults(
                    device,
                    sizeQueries,
                    0,
                    batches.size,
                    sizes,
                    java.lang.Long.BYTES.toLong(),
                    VK_QUERY_RESULT_64_BIT,
                ),
                "read compacted BLAS sizes",
            )
            compactSizes = LongArray(batches.size)
            sizes.get(compactSizes)
            vkDestroyQueryPool(device, sizeQueries, null)
            sizeQueries = 0L
        } finally {
            MemoryUtil.memFree(sizes)
        }
    }

    private fun recordPageCopy(cmd: VkCommandBuffer, first: Int, end: Int, bytes: Long) {
        // All or none of a page moves. Only after the last traversal of the
        // old TLAS has completed may its source buffer be freed.
        val replacements = allocateBottomPage(first, end, bytes, compactSizes!!)
        for (i in first until end) {
            MemoryStack.stackPush().use { s ->
                val batch = batches.get(i)
                val compact = replacements.get(i - first)
                vkCmdCopyAccelerationStructureKHR(
                    cmd,
                    VkCopyAccelerationStructureInfoKHR.calloc(s)
                        .`sType$Default`()
                        .src(batch.acceleration!!.handle)
                        .dst(compact.handle)
                        .mode(VK_COPY_ACCELERATION_STRUCTURE_MODE_COMPACT_KHR),
                )
                val offset =
                    i.toLong() * VkAccelerationStructureInstanceKHR.SIZEOF +
                        VkAccelerationStructureInstanceKHR.ACCELERATIONSTRUCTUREREFERENCE
                vkCmdUpdateBuffer(cmd, instances!!.handle, offset, s.longs(compact.address))
                batches.set(i, batch.withStructure(compact))
                retired.add(batch.acceleration)
            }
        }
    }

    private fun recordCompaction(cmd: VkCommandBuffer) {
        if (compactSizes == null) {
            readCompactSizes()
        }
        MemoryStack.stackPush().use { s ->
            val sync = VkMemoryBarrier.calloc(1, s)
            sync
                .get(0)
                .`sType$Default`()
                .srcAccessMask(VK_ACCESS_MEMORY_READ_BIT or VK_ACCESS_MEMORY_WRITE_BIT)
                .dstAccessMask(
                    (VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR or
                        VK_ACCESS_ACCELERATION_STRUCTURE_WRITE_BIT_KHR) or
                        VK_ACCESS_TRANSFER_WRITE_BIT
                )
            vkCmdPipelineBarrier(
                cmd,
                VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR or
                    VK_PIPELINE_STAGE_TRANSFER_BIT,
                0,
                sync,
                null,
                null,
            )
            var saved = 0L
            var copied = 0L
            while (nextCopy < batches.size) {
                val storage = batches.get(nextCopy).acceleration!!.storage
                var end = nextCopy
                var bytes = 0L
                var valid = true
                while (end < batches.size && batches.get(end).acceleration!!.storage === storage) {
                    val size = compactSizes!![end++]
                    if (size <= 0 || size > storage.size) {
                        valid = false
                    } else {
                        bytes += align(size, 256)
                    }
                }
                if (valid && bytes < storage.size && bytes <= copyBudget) {
                    if (copied + bytes > copyBudget) break
                    try {
                        recordPageCopy(cmd, nextCopy, end, bytes)
                    } catch (e: PrimaryCompute.VulkanFailure) {
                        if (
                            e.result != VK_ERROR_OUT_OF_DEVICE_MEMORY &&
                                e.result != VK_ERROR_TOO_MANY_OBJECTS
                        )
                            throw e
                        System.out.println("PRISM_BLAS_COMPACT stopped at allocation limit")
                        nextCopy = batches.size
                        break
                    }
                    saved += storage.size - bytes
                    copied += bytes
                }
                nextCopy = end
            }
            if (!retired.isEmpty()) {
                sync
                    .get(0)
                    .srcAccessMask(
                        VK_ACCESS_TRANSFER_WRITE_BIT or
                            VK_ACCESS_ACCELERATION_STRUCTURE_WRITE_BIT_KHR
                    )
                    .dstAccessMask(
                        VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR or
                            VK_ACCESS_ACCELERATION_STRUCTURE_WRITE_BIT_KHR
                    )
                vkCmdPipelineBarrier(
                    cmd,
                    VK_PIPELINE_STAGE_TRANSFER_BIT or
                        VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
                    VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
                    0,
                    sync,
                    null,
                    null,
                )
                recordBuild(cmd, s, instanceGeometry(s), batches.size, true, top!!)
                barrier(
                    cmd,
                    s,
                    VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                    VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR,
                )
            }
            compaction = Compaction.COPY_RECORDED
            System.out.printf(
                "PRISM_BLAS_COMPACT count=%d storageBytesSaved=%d copiedBytes=%d remaining=%d%n",
                retired.size,
                saved,
                copied,
                batches.size - nextCopy,
            )
        }
    }

    fun recordScene(cmd: VkCommandBuffer) {
        if (compaction == Compaction.COPY) {
            recordCompaction(cmd)
        }
        if (recorded) return
        if (extMicromap != 0L) {
            MemoryStack.stackPush().use { s ->
                vkCmdBuildMicromapsEXT(cmd, extBuild(s))
                // The EXT micromap stage has a 64-bit mask. A global dependency
                // covers its writes and scratch reuse on Vulkan 1.2 queues.
                val dependency = VkMemoryBarrier.calloc(1, s)
                dependency
                    .get(0)
                    .`sType$Default`()
                    .srcAccessMask(VK_ACCESS_MEMORY_WRITE_BIT)
                    .dstAccessMask(VK_ACCESS_MEMORY_READ_BIT or VK_ACCESS_MEMORY_WRITE_BIT)
                vkCmdPipelineBarrier(
                    cmd,
                    VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                    VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
                    0,
                    dependency,
                    null,
                    null,
                )
            }
        } else if (opacityMicromap != null) {
            MemoryStack.stackPush().use { s ->
                recordBuild(cmd, s, microGeometry(s), microCount, false, opacityMicromap!!)
                barrier(
                    cmd,
                    s,
                    VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
                    VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR or
                        VK_ACCESS_ACCELERATION_STRUCTURE_WRITE_BIT_KHR,
                )
            }
        }
        if (clustered) {
            MemoryStack.stackPush().use { s ->
                recordClusters(cmd, s, false)
                barrier(
                    cmd,
                    s,
                    VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
                    (VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR or
                        VK_ACCESS_ACCELERATION_STRUCTURE_WRITE_BIT_KHR) or
                        VK_ACCESS_INDIRECT_COMMAND_READ_BIT,
                )
                recordClusters(cmd, s, true)
                barrier(cmd, s, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_ACCESS_TRANSFER_READ_BIT)
                val copies = VkBufferCopy.calloc(Math.min(128, batches.size), s)
                val instanceTarget = if (partitioned()) partitionedInstances else instances
                val instanceStride =
                    if (partitioned()) VkPartitionedAccelerationStructureWriteInstanceDataNV.SIZEOF
                    else VkAccelerationStructureInstanceKHR.SIZEOF
                val addressField =
                    if (partitioned())
                        VkPartitionedAccelerationStructureWriteInstanceDataNV.ACCELERATIONSTRUCTURE
                    else VkAccelerationStructureInstanceKHR.ACCELERATIONSTRUCTUREREFERENCE
                var start = 0
                while (start < batches.size) {
                    copies.limit(Math.min(copies.capacity(), batches.size - start))
                    for (local in 0 until copies.limit()) {
                        val i = start + local
                        copies
                            .get(local)
                            .srcOffset(8L * i)
                            .dstOffset(i.toLong() * instanceStride + addressField)
                            .size(8L)
                    }
                    vkCmdCopyBuffer(cmd, clusterBottomRefs.handle, instanceTarget!!.handle, copies)
                    start += copies.capacity()
                }
                val m = VkMemoryBarrier.calloc(1, s)
                m.get(0)
                    .`sType$Default`()
                    .srcAccessMask(VK_ACCESS_TRANSFER_WRITE_BIT)
                    .dstAccessMask(VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR)
                vkCmdPipelineBarrier(
                    cmd,
                    VK_PIPELINE_STAGE_TRANSFER_BIT,
                    VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
                    0,
                    m,
                    null,
                    null,
                )
                System.out.println("PRISM_CLAS_BUILDS_RECORDED")
            }
        } else {
            for (batch in batches) {
                MemoryStack.stackPush().use { s ->
                    recordBuild(
                        cmd,
                        s,
                        triangles(s, batch.first, batch.vertices, batch.mapped),
                        batch.vertices,
                        false,
                        batch.acceleration!!,
                    )
                    barrier(
                        cmd,
                        s,
                        VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
                        VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR or
                            VK_ACCESS_ACCELERATION_STRUCTURE_WRITE_BIT_KHR,
                    )
                }
            }
        }
        MemoryStack.stackPush().use { s ->
            if (compaction == Compaction.BUILD) {
                recordSizes(cmd, s)
            }
            if (partitioned()) {
                val build =
                    VkBuildPartitionedAccelerationStructureInfoNV.calloc(s)
                        .`sType$Default`()
                        .input(partitionedInput(s))
                        .srcAccelerationStructureData(0L)
                        .dstAccelerationStructureData(partitionedTop.address)
                        .scratchData(scratchAddress)
                        .srcInfos(partitionedCommand.address)
                        .srcInfosCount(partitionedCommandCount.address)
                vkCmdBuildPartitionedAccelerationStructuresNV(cmd, build)
                System.out.println("PRISM_PTLAS_BUILD_RECORDED")
            } else {
                recordBuild(cmd, s, instanceGeometry(s), batches.size, true, top!!)
            }
            var readers = VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT
            if (
                PathDispatch.selected().isRayGen() &&
                    device.getCapabilities().VK_KHR_ray_tracing_pipeline
            ) {
                readers =
                    readers or KHRRayTracingPipeline.VK_PIPELINE_STAGE_RAY_TRACING_SHADER_BIT_KHR
            }
            barrier(cmd, s, readers, VK_ACCESS_ACCELERATION_STRUCTURE_READ_BIT_KHR)
        }
        recorded = true
        releaseInputsPending = true
        System.out.println("PRISM_RT_BUILDS_RECORDED")
    }

    private fun recordBuild(
        cmd: VkCommandBuffer,
        s: MemoryStack,
        geometry: VkAccelerationStructureGeometryKHR.Buffer,
        count: Int,
        topLevel: Boolean,
        target: Acceleration,
    ) {
        val builds = VkAccelerationStructureBuildGeometryInfoKHR.calloc(1, s)
        builds
            .get(0)
            .set(info(s, geometry, topLevel))
            .dstAccelerationStructure(target.handle)
            .scratchData()
            .deviceAddress(scratchAddress)
        val range = VkAccelerationStructureBuildRangeInfoKHR.calloc(s).primitiveCount(count)
        vkCmdBuildAccelerationStructuresKHR(cmd, builds, s.pointers(range.address()))
    }

    override fun close() {
        if (sizeQueries != 0L) {
            vkDestroyQueryPool(device, sizeQueries, null)
        }
        sizeQueries = 0L
        for (i in structures.size - 1 downTo 0) {
            vkDestroyAccelerationStructureKHR(device, structures.get(i).handle, null)
        }
        structures.clear()
        if (extMicromap != 0L) {
            vkDestroyMicromapEXT(device, extMicromap, null)
        }
        extMicromap = 0L
        for (b in buffers) {
            vkDestroyBuffer(device, b.handle, null)
            vkFreeMemory(device, b.memory, null)
        }
        buffers.clear()
    }

    companion object {
        private val AS_STORAGE: Int =
            VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_STORAGE_BIT_KHR or
                VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT
        private val PAGE_BYTES: Long = 8L shl 20

        @JvmStatic
        fun available(device: VkDevice): Boolean =
            device.getCapabilities().VK_KHR_acceleration_structure &&
                device.getCapabilities().VK_KHR_ray_query

        private fun align(ptr: Long, alignment: Int): Long =
            (ptr + alignment - 1L) and -(alignment.toLong())

        private fun barrier(cmd: VkCommandBuffer, s: MemoryStack, dstStage: Int, dstAccess: Int) {
            val m = VkMemoryBarrier.calloc(1, s)
            m.get(0)
                .`sType$Default`()
                .srcAccessMask(VK_ACCESS_ACCELERATION_STRUCTURE_WRITE_BIT_KHR)
                .dstAccessMask(dstAccess)
            vkCmdPipelineBarrier(
                cmd,
                VK_PIPELINE_STAGE_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
                dstStage,
                0,
                m,
                null,
                null,
            )
        }
    }
}
