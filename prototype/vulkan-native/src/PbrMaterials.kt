package prism.primary

import java.awt.Rectangle
import java.io.BufferedReader
import java.io.IOException
import java.io.InputStreamReader
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.Path
import java.security.MessageDigest
import java.security.NoSuchAlgorithmException
import java.util.HashMap
import java.util.HexFormat
import java.util.zip.ZipFile
import javax.imageio.ImageIO
import javax.imageio.stream.MemoryCacheImageInputStream

/** Binds local PBR sheets to MTL1 frames without changing capture IDs or raw material bytes. */
class PbrMaterials {
    @JvmRecord
    data class Binding(
        val levelTable: Int,
        val roughness: Double,
        val scatterRadius: Double,
        val scatterWeight: Double,
    )

    @JvmRecord
    private data class Profile(
        val path: String,
        val width: Int,
        val height: Int,
        val roughness: Double,
        val radius: Double,
        val weight: Double,
    )

    @JvmRecord
    private data class Frame(val pixels: Int, val width: Int, val height: Int, val cutout: Boolean)

    private val archive: ZipFile
    private val profiles: MutableMap<String, Profile> = HashMap<String, PbrMaterials.Profile>()
    private val frames: MutableMap<Frame, Binding?> =
        HashMap<PbrMaterials.Frame, PbrMaterials.Binding?>()
    private val sha256: MessageDigest

    @Throws(IOException::class)
    constructor(archive: ZipFile) {
        this.archive = archive
        try {
            sha256 = MessageDigest.getInstance("SHA-256")
        } catch (impossible: NoSuchAlgorithmException) {
            throw AssertionError(impossible)
        }
        val index = archive.getEntry("materials.tsv")
        if (index == null) throw IOException("PBR archive is missing materials.tsv")
        BufferedReader(InputStreamReader(archive.getInputStream(index), StandardCharsets.UTF_8))
            .use { reader ->
                // Authoring statistics may follow the binding column.
                val header = reader.readLine()
                if (header == null || !(header.equals(HEADER) || header.startsWith(HEADER + "\t")))
                    throw IOException("Unsupported PBR material table")
                while (true) {
                    val line = reader.readLine() ?: break
                    val row = java.util.regex.Pattern.compile("\t").split(line, -1)
                    if (row.size < 13) throw IOException("Malformed PBR material row")
                    if (row[12].equals("alias") || row[12].equals("ambiguous")) continue
                    if (
                        !row[12].equals("native") ||
                            !row[0].startsWith("minecraft:") ||
                            row[3].length != 64
                    )
                        throw IOException("Invalid PBR binding for " + row[0])
                    val profile =
                        Profile(
                            row[0].substring("minecraft:".length),
                            Integer.parseInt(row[1]),
                            Integer.parseInt(row[2]),
                            value(row[5], 1.0),
                            value(row[8], 64.0),
                            value(row[9], 1.0),
                        )
                    if (profiles.putIfAbsent(row[3], profile) != null)
                        throw IOException("Duplicate PBR frame for " + row[0])
                }
            }
    }

    private fun updateWord(rgba: Int) {
        var shift = 0
        while (shift < 32) {
            sha256.update((rgba ushr shift).toByte())
            shift += 8
        }
    }

    @Throws(IOException::class)
    fun bind(
        table: TransportTables,
        scene: IntArray,
        pixels: Int,
        width: Int,
        height: Int,
        cutout: Boolean,
    ): Binding? {
        // MTL1 shares frames across block states and biome tints. Cache misses
        // as well, but keep different cutout policies in separate mip chains.
        val frame = Frame(pixels, width, height, cutout)
        if (frames.containsKey(frame)) return frames.get(frame)
        updateWord(width)
        updateWord(height)
        for (i in 0 until width * height) {
            val rgba = scene[pixels + i]
            updateWord(if ((rgba ushr 24) == 0) 0 else rgba)
        }
        val profile = profiles.get(HexFormat.of().formatHex(sha256.digest()))
        var binding: Binding? = null
        if (profile != null) {
            if (profile.width != width || profile.height != height)
                throw IOException("PBR frame dimensions disagree with MTL1 for " + profile.path)
            val maps =
                Maps(
                    readFrame("normal", profile),
                    readFrame("surface", profile),
                    readFrame("f0", profile),
                )
            val levelTable = maps.append(table, frame, scene)
            binding = Binding(levelTable, profile.roughness, profile.radius, profile.weight)
        }
        frames.put(frame, binding)
        return binding
    }

    @Throws(IOException::class)
    private fun readFrame(channel: String, profile: Profile): IntArray {
        val name = channel + "/" + profile.path + ".png"
        val entry = archive.getEntry(name)
        if (entry == null) throw IOException("Missing PBR map " + name)
        val w = profile.width
        val h = profile.height
        val reader = ImageIO.getImageReadersByFormatName("png").next()
        try {
            archive.getInputStream(entry).use { input ->
                MemoryCacheImageInputStream(input).use { image ->
                    reader.setInput(image, true, true)
                    if (reader.getWidth(0) % w != 0 || reader.getHeight(0) % h != 0)
                        throw IOException("PBR sheet does not match frame size for " + name)
                    val params = reader.getDefaultReadParam()
                    params.setSourceRegion(Rectangle(0, 0, w, h))
                    return reader.read(0, params).getRGB(0, 0, w, h, null, 0, w)
                }
            }
        } finally {
            reader.dispose()
        }
    }

    @JvmRecord
    private data class Maps(val normal: IntArray, val surface: IntArray, val f0: IntArray) {
        fun append(table: TransportTables, frame: Frame, scene: IntArray): Int {
            val levels =
                if (TransportSettings.MIPMAPS) TransportTables.mipLevels(frame.width, frame.height)
                else 0
            val offsets = table.reserve(1 + levels)
            for (level in 0..levels) {
                val step = 1 shl level
                val width = Math.ceilDiv(frame.width, step)
                val height = Math.ceilDiv(frame.height, step)
                var address =
                    table.reserve(Math.multiplyExact(2, Math.multiplyExact(width, height)))
                table.put(offsets + level, address)
                var y = 0
                while (y < frame.height) {
                    var x = 0
                    while (x < frame.width) {
                        filter(table, address, frame, scene, x, y, step)
                        address += 2
                        x += step
                    }
                    y += step
                }
            }
            return offsets
        }

        // Integrate the original footprint so odd edge cells keep their actual
        // area. Unresolved normal variation broadens the GGX slope distribution.
        private fun filter(
            table: TransportTables,
            address: Int,
            frame: Frame,
            scene: IntArray,
            x: Int,
            y: Int,
            step: Int,
        ) {
            val right = Math.min(frame.width, x + step)
            val bottom = Math.min(frame.height, y + step)
            var weight = 0.0
            var nx = 0.0
            var ny = 0.0
            var spread = 0.0
            var metal = 0.0
            var red = 0.0
            var green = 0.0
            var blue = 0.0
            for (v in y until bottom) {
                for (u in x until right) {
                    val i = v * frame.width + u
                    val a = if (frame.cutout) (scene[frame.pixels + i] ushr 24) / 255.0 else 1.0
                    val dx = (((normal[i] shr 16) and 255) - 128) / 127.0
                    val dy = (((normal[i] shr 8) and 255) - 128) / 127.0
                    val r = ((surface[i] shr 16) and 255) / 255.0
                    weight += a
                    nx += a * dx
                    ny += a * dy
                    spread += a * (r * r * r * r + dx * dx + dy * dy)
                    metal += a * ((surface[i] shr 8) and 255)
                    red += a * ((f0[i] shr 16) and 255)
                    green += a * ((f0[i] shr 8) and 255)
                    blue += a * (f0[i] and 255)
                }
            }
            if (weight == 0.0) return
            nx /= weight
            ny /= weight
            val roughness =
                Math.sqrt(Math.sqrt(Math.clamp(spread / weight - nx * nx - ny * ny, 0.0, 1.0)))
            val coverage = weight / ((right - x) * (bottom - y))
            table.put(
                address,
                pack(128 + 127 * nx, 128 + 127 * ny, 255 * roughness, metal / weight),
            )
            table.put(
                address + 1,
                pack(red / weight, green / weight, blue / weight, 255 * coverage),
            )
        }

        companion object {
            private fun pack(x: Double, y: Double, z: Double, w: Double): Int =
                (((Math.round(x)).toInt() or ((Math.round(y)).toInt() shl 8)) or
                    ((Math.round(z)).toInt() shl 16)) or ((Math.round(w)).toInt() shl 24)
        }
    }

    companion object {
        private const val HEADER: String =
            "sprite\tframeWidth\tframeHeight\tframeSha256\tprofile\troughness\tmetallic\tior\tscatterRadius\tscatterWeight\tlayers\temission\tbinding"

        @Throws(IOException::class)
        @JvmStatic
        fun open(directory: Path): ZipFile? {
            val configured = System.getProperty("prism.pbr")
            val file =
                if (configured == null) directory.resolve("materials.pbr.zip")
                else Path.of(configured)
            if (configured == null && Files.notExists(file)) return null
            return ZipFile(file.toFile())
        }

        @Throws(IOException::class)
        private fun value(field: String, max: Double): Double {
            val result = java.lang.Double.parseDouble(field)
            if (!java.lang.Double.isFinite(result) || result < 0 || result > max)
                throw IOException("Invalid PBR material parameter " + field)
            return result
        }
    }
}
