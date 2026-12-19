package prism.primary

/** Binding 11 has two banks of 16-byte records owned by one renderer. */
@JvmRecord
data class ReservoirLayout(
    val mode: Mode,
    val tileSize: Int,
    val bytes: Long,
    val definitions: String,
) {
    constructor(mode: Mode, tileSize: Int, bytes: Long) : this(mode, tileSize, bytes, "") {}

    enum class Mode {
        DI,
        SCENE,
        SCENE_REALTIME,
        INDEPENDENT,
        GUIDED,
        FOG,
        COMBINED,
    }

    fun combined(): Boolean = mode == Mode.COMBINED

    fun guided(): Boolean = mode == Mode.GUIDED

    // Standalone linear accumulation follows the two proposal banks and
    // precedes the optional camera medium record. Budget the banks first.
    fun accumulationBytes(width: Int, height: Int, availableBytes: Long): Long {
        val required = 16L * width * height
        return if (required <= historyBudget(availableBytes) - bytes) required else 0L
    }

    // Only the surface key is unconditional. Allocate contiguous records
    // and emit their shader offsets from the very same plan used for sizing.
    private class TileRecords {
        val defines: StringBuilder = StringBuilder()
        var count: Int = 1

        constructor(emitters: Boolean, glass: Boolean, scattering: Boolean) {
            reserve("DI", "DI_SLOT", 2, TransportSettings.DI && emitters)
            reserve("PT", "PT_SLOT", 1, TransportSettings.PT)
            reserve("GI", "GI_SLOT", 4, TransportSettings.GI)
            reserve("CONDITIONAL", "SUFFIX_SLOT", 1, TransportSettings.option("conditional", true))
            reserve(
                "GRADIENT",
                "GRADIENT_SLOT",
                1,
                TransportSettings.option("temporalGradient", true),
            )
            reserve("VOLUME", "FOG_SLOT", 2, TransportSettings.option("volumeReuse", true))
            reserve("AREA", "AREA_SLOT", 1, TransportSettings.AREA)
            reserve("SSS", "SSS_SLOT", 1, scattering)
            reserve("SMS", "SMS_SLOT", 1, glass && TransportSettings.option("sms", true))
            defines.append("#define HISTORY_STRIDE ").append(count).append('\n')
        }

        private fun reserve(feature: String, slot: String, records: Int, enabled: Boolean) {
            if (!enabled) return
            TransportSettings.define(defines, "PRISM_" + feature, true)
            defines.append("#define ").append(slot).append(' ').append(count).append('\n')
            count += records
        }
    }

    /** DI uses modes 3 and 4. Scene replay uses 1 and 2. */
    fun shaderMode(): Int {
        if (combined()) return 4 + tileSize
        return if (mode == Mode.FOG) -1 else (if (mode == Mode.DI) 2 + tileSize else tileSize)
    }

    companion object {
        const val SPATIAL_RECORDS: Int = 6

        private fun historyBudget(maxBytes: Long): Long {
            val budgetMiB = Integer.getInteger("prism.historyMiB", 272)
            if (budgetMiB <= 0) throw IllegalArgumentException("historyMiB must be positive")
            return Math.min(maxBytes, budgetMiB * 1048576L)
        }

        @JvmStatic
        fun choose(width: Int, height: Int, maxBytes: Long, scene: IntArray): ReservoirLayout {
            val emission = 2 + scene[0] + scene[1]
            val hasEmitters = scene[emission + 3] > 0
            val oldFogSwitch = System.getProperty("prism.fog.resampling")
            var requested =
                System.getProperty(
                    "prism.restir",
                    if (oldFogSwitch != null) "fog"
                    else (if (TransportSettings.UNIFIED) "combined" else "di"),
                )
            if (requested == "realtime" && TransportSettings.UNIFIED) {
                throw IllegalArgumentException(
                    "Use prism.restir=realtime with prism.transport=legacy. For volume transport, select prism.transport=realtime alone."
                )
            }
            if (TransportSettings.VOLUME_WALK) {
                requested = "independent"
            }
            val mode =
                when (requested) {
                    "combined" -> Mode.COMBINED
                    "di" -> Mode.DI
                    "scene" -> Mode.SCENE
                    "realtime" -> Mode.SCENE_REALTIME
                    "independent" -> Mode.INDEPENDENT
                    "fog" -> Mode.FOG
                    else ->
                        throw IllegalArgumentException(
                            "prism.restir must be combined, di, scene, realtime, independent or fog"
                        )
                }
            if (TransportSettings.WAVEFRONT && mode != Mode.COMBINED)
                throw IllegalArgumentException(
                    "prism.transport=wavefront requires prism.restir=combined"
                )
            if (mode == Mode.COMBINED) {
                val glass = scene[scene.size - 4]
                val records =
                    TileRecords(hasEmitters, scene[glass] > 0, TransportTables.hasSubsurface(scene))
                val budget = historyBudget(maxBytes)
                var tile = if (TransportSettings.ADAPTIVE) 2 else 1
                while (tile <= 16) {
                    val tiles = Math.ceilDiv(width, tile) * (Math.ceilDiv(height, tile)).toLong()
                    var bytes = 32L * (4 + tiles * records.count)
                    if (TransportSettings.SPATIAL) {
                        bytes += 16L * SPATIAL_RECORDS * tiles
                    }
                    if (bytes <= budget)
                        return ReservoirLayout(mode, tile, bytes, records.defines.toString())
                    tile *= 2
                }
                throw IllegalArgumentException(
                    "Combined reservoir history exceeds the device or historyMiB budget"
                )
            }
            if (mode == Mode.INDEPENDENT || (mode == Mode.DI && !hasEmitters)) {
                val defines = StringBuilder()
                if (TransportSettings.UNIFIED) {
                    TransportSettings.define(defines, "PRISM_INDEPENDENT", true)
                    TransportSettings.define(defines, "PRISM_AREA", TransportSettings.AREA)
                    TransportSettings.define(
                        defines,
                        "PRISM_SSS",
                        TransportTables.hasSubsurface(scene),
                    )
                }
                if (TransportSettings.REALTIME && TransportSettings.option("guiding", true)) {
                    // Two banks. Each cell has a key, a count, two direct light
                    // scores and eight directional masses. No stored radiance.
                    val bytesPerCell = 2L * 3 * 16
                    val cells =
                        Integer.highestOneBit(
                            (Math.min(65536L, historyBudget(maxBytes) / bytesPerCell)).toInt()
                        )
                    if (cells > 0) {
                        defines.append("#define PRISM_GUIDE_CELLS ").append(cells).append("u\n")
                        return ReservoirLayout(
                            Mode.GUIDED,
                            0,
                            cells * bytesPerCell,
                            defines.toString(),
                        )
                    }
                }
                return ReservoirLayout(Mode.INDEPENDENT, 0, 16L, defines.toString())
            }
            if (mode == Mode.FOG) {
                val bytes = 32L * ((width + 1L) / 2) * ((height + 1L) / 2)
                val enabled = oldFogSwitch == null || java.lang.Boolean.parseBoolean(oldFogSwitch)
                if (enabled && bytes <= maxBytes) return ReservoirLayout(mode, 2, bytes)
                return ReservoirLayout(mode, 0, 16L)
            }
            if (mode == Mode.SCENE || mode == Mode.DI || mode == Mode.SCENE_REALTIME) {
                // The four camera vectors in each bank describe the actual source dispatch.
                for (tile in 1..2) {
                    val records = ((width + tile - 1L) / tile) * ((height + tile - 1L) / tile)
                    val bytes = 32L * (4 + (if (mode == Mode.DI) 2 else 1) * records)
                    if (bytes <= maxBytes) return ReservoirLayout(mode, tile, bytes)
                }
                System.out.println(
                    "PRISM_RESTIR_FALLBACK reason=history exceeds maxStorageBufferRange"
                )
                if (mode == Mode.SCENE_REALTIME) return ReservoirLayout(mode, 0, 16L)
            }
            // Binding 11 is statically referenced even with sampling history disabled.
            return ReservoirLayout(Mode.INDEPENDENT, 0, 16L)
        }
    }
}
