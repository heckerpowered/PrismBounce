package prism.primary

import java.io.IOException
import java.nio.file.Files
import java.nio.file.Path
import java.util.Arrays
import java.util.Properties

/** Scene-local sampling data. All offsets are absolute uint indices into binding 1. */
class TransportTables {
    private val base: Int
    private var words: IntArray = IntArray(4096)
    private var length: Int = 0
    private val settings: Properties

    private constructor(base: Int, settings: Properties) {
        this.base = base
        this.settings = settings
    }

    fun reserve(count: Int): Int {
        val at = length
        length = Math.addExact(length, count)
        if (length > words.size) {
            words = Arrays.copyOf(words, Math.max(length, words.size + words.size / 2))
        }
        return Math.addExact(base, at)
    }

    fun put(address: Int, value: Int) {
        words[address - base] = value
    }

    fun putFloat(address: Int, value: Double) {
        put(address, java.lang.Float.floatToIntBits(value.toFloat()))
    }

    // The outermost PFT1 tile encloses all finer levels. Its Y base is
    // world zero, with 384 layers from -64 through 319. Keep the PBM1
    // bounds too, since a single far tile need not enclose the native mesh.
    private fun captureBounds(address: Int, scene: IntArray, farTable: Int) {
        val tile = if (farTable == 0) 0 else scene[farTable + scene[farTable]]
        val span = if (tile == 0) 0f else scene[tile + 3].toFloat() * scene[tile + 4]
        for (axis in 0 until 3) {
            var low = 0f
            var high = 0f
            if (scene[3] > 0) {
                low = java.lang.Float.intBitsToFloat(scene[6 + axis])
                high = java.lang.Float.intBitsToFloat(scene[9 + axis])
            }
            if (tile != 0) {
                val base = java.lang.Float.intBitsToFloat(scene[tile + axis])
                val start = if (axis == 1) base - 64 else base
                val end = base + (if (axis == 1) 320f else span)
                low = if (scene[3] > 0) Math.min(low, start) else start
                high = if (scene[3] > 0) Math.max(high, end) else end
            }
            putFloat(address + axis, low.toDouble())
            putFloat(address + 3 + axis, high.toDouble())
        }
    }

    fun number(name: String, defaultValue: Double, min: Double, max: Double): Double {
        val value =
            java.lang.Double.parseDouble(
                settings.getProperty(name, java.lang.Double.toString(defaultValue))
            )
        if (!java.lang.Double.isFinite(value) || value < min || value > max)
            throw IllegalArgumentException(name)
        return value
    }

    private fun portals(header: Int) {
        val count = Integer.parseInt(settings.getProperty("portals", "0"))
        if (count < 0 || count > 64) throw IllegalArgumentException("portals must be 0..64")
        val start = reserve(count * 9)
        put(header + 2, start)
        put(header + 3, count)
        for (i in 0 until count) {
            val name = "portal." + i
            val values =
                java.util.regex.Pattern.compile("[,\\s]+")
                    .split(settings.getProperty(name, "").trim { it <= ' ' })
            if (values.size != 9)
                throw IllegalArgumentException(name + " needs corner and two edge vectors")
            val a = FloatArray(9)
            for (k in 0 until a.size) {
                a[k] = java.lang.Float.parseFloat(values[k])
                if (!java.lang.Float.isFinite(a[k])) throw IllegalArgumentException(name)
                putFloat(start + 9 * i + k, a[k].toDouble())
            }
            val u = org.joml.Vector3f(a[3], a[4], a[5])
            val v = org.joml.Vector3f(a[6], a[7], a[8])
            if (!(u.cross(v).lengthSquared() > 1.0e-10f))
                throw IllegalArgumentException("Degenerate " + name)
        }
    }

    @Throws(IOException::class)
    private fun materials(scene: IntArray, header: Int, library: PbrMaterials?): Int {
        val mtl = 2 + scene[0]
        val count = scene[mtl + 1]
        // Keep in sync with surfaceTable() in prism-primary.comp.
        val records = reserve(Math.multiplyExact(7, count))
        var matched = 0
        val scattering = BooleanArray(count)
        var hasScattering = false
        val roughness = number("roughness", 0.6, 0.0, 1.0)
        for (i in 0 until count) {
            val at = mtl + 4 + i * 8
            val entry = records + i * 7
            val width = scene[at]
            val height = scene[at + 1]
            val offset = scene[at + 2]
            if (
                width <= 0 ||
                    height <= 0 ||
                    offset < 0 ||
                    offset + width.toLong() * height > scene[mtl + 3]
            )
                throw IllegalArgumentException("Invalid MTL1 texel range for material " + i)
            val pixels = mtl + scene[mtl + 2] + offset
            val cutout = scene[at + 3] == 1
            val pbr =
                if (library == null) null
                else library.bind(this, scene, pixels, width, height, cutout)
            val key = "material." + i + "."
            putFloat(
                entry + 2,
                number(key + "roughness", if (pbr == null) roughness else pbr.roughness, 0.0, 1.0),
            )
            if (pbr != null) {
                matched++
                put(entry + 5, pbr.levelTable)
                put(entry + 6, if (settings.containsKey(key + "roughness")) 1 else 0)
            }
            // Translucent layers are absent from the camera's surface query.
            // They should not allocate a connected diffusion index on their own.
            val defaultRadius = if (pbr == null || scene[at + 3] == 2) 0.0 else pbr.scatterRadius
            val radius = number(key + "scatterRadius", defaultRadius, 0.0, 64.0)
            val defaultWeight = if (pbr != null && pbr.scatterRadius > 0) pbr.scatterWeight else 0.5
            val weight = number(key + "scatterWeight", defaultWeight, 0.0, 1.0)
            scattering[i] = TransportSettings.SSS && radius > 0 && weight > 0
            hasScattering = hasScattering or scattering[i]
            putFloat(entry + 3, if (scattering[i]) radius else 0.0)
            putFloat(entry + 4, weight)
            if (TransportSettings.MIPMAPS) {
                mipChain(entry, width, height, scene, pixels, cutout)
            }
        }
        if (library != null) {
            System.out.printf(
                "PRISM_PBR matched=%d materials=%d fallback=%d%n",
                matched,
                count,
                count - matched,
            )
        }
        if (hasScattering) {
            put(header + 8, SubsurfaceGroups.append(this, scene, scattering))
        }
        return records
    }

    // Each level has its own dimensions. Downsample in linear light and do not
    // bleed invisible sprite borders into cutouts, even for non-power-of-two sprites.
    private fun mipChain(
        entry: Int,
        w: Int,
        h: Int,
        scene: IntArray,
        pixels: Int,
        cutout: Boolean,
    ) {
        var w = w
        var h = h
        val baseWidth = w
        val baseHeight = h
        val levels = mipLevels(w, h)
        if (levels == 0) return
        val descriptors = reserve(3 * levels)
        put(entry, descriptors)
        put(entry + 1, levels)
        val texels = DoubleArray(Math.multiplyExact(4, Math.multiplyExact(w, h)))
        for (i in 0 until w * h) {
            val rgba = scene[pixels + i]
            val a = if (cutout) (rgba ushr 24) / 255.0 else 1.0
            texels[4 * i + 3] = a
            for (c in 0 until 3) {
                val x = ((rgba ushr (8 * c)) and 255) / 255.0
                texels[4 * i + c] =
                    a * (if (x <= 0.04045) x / 12.92 else Math.pow((x + 0.055) / 1.055, 2.4))
            }
        }
        for (level in 0 until levels) {
            val nextW = (w + 1) / 2
            val nextH = (h + 1) / 2
            val data = reserve(nextW * nextH)
            val coverage = cutout && (TransportSettings.COVERAGE_MIPS || TransportSettings.BILINEAR)
            val alpha = if (coverage) reserve(Math.ceilDiv(nextW * nextH, 4)) else 0
            val step = 1L shl (level + 1)
            put(descriptors + 3 * level, data)
            put(descriptors + 3 * level + 1, nextW)
            put(descriptors + 3 * level + 2, nextH)
            for (y in 0 until nextH) {
                for (x in 0 until nextW) {
                    val dst = y * nextW + x
                    for (c in 0 until 4) {
                        var sum = 0.0
                        for (j in 2 * y until Math.min(2 * y + 2, h)) {
                            for (k in 2 * x until Math.min(2 * x + 2, w)) {
                                sum += texels[4 * (w * j + k) + c]
                            }
                        }
                        texels[4 * dst + c] = sum
                    }
                    val scale = 1023 / Math.max(1.0e-12, texels[4 * dst + 3])
                    var rgb = 0
                    for (c in 0 until 3) {
                        rgb =
                            rgb or ((Math.round(texels[4 * dst + c] * scale)).toInt() shl (c * 10))
                    }
                    put(data + dst, rgb)
                    if (coverage) {
                        // The sums retain original texel counts, including the
                        // smaller last block of an odd-sized sprite.
                        val cells =
                            Math.min(step, baseWidth - x * step) *
                                Math.min(step, baseHeight - y * step)
                        val value = (Math.round(255 * texels[4 * dst + 3] / cells)).toInt()
                        words[alpha - base + dst / 4] =
                            words[alpha - base + dst / 4] or (value shl (8 * (dst and 3)))
                    }
                }
            }
            w = nextW
            h = nextH
        }
    }

    companion object {
        @Throws(IOException::class)
        @JvmStatic
        fun append(scene: IntArray, directory: Path, originY: Double, farTable: Int): IntArray {
            val settings = Properties()
            val file = directory.resolve("transport.properties")
            if (Files.isRegularFile(file)) {
                Files.newBufferedReader(file).use { reader -> settings.load(reader) }
            }
            val table = TransportTables(scene.size, settings)
            val header = table.reserve(if (TransportSettings.VOLUME_WALK) 16 else 10)
            if (TransportSettings.VOLUME_WALK) {
                table.captureBounds(header + 10, scene, farTable)
            }
            PbrMaterials.open(directory).use { archive ->
                val library = if (archive == null) null else PbrMaterials(archive)
                table.put(header, table.materials(scene, header, library))
            }
            table.putFloat(
                header + 5,
                table.number("seaLevel", 63.0, (-4096).toDouble(), 4096.0) - originY,
            )
            table.putFloat(header + 6, table.number("apertureRadius", 0.0, 0.0, 2.0))
            table.putFloat(header + 7, table.number("focusDistance", 8.0, 0.01, 1000000.0))
            if (TransportSettings.ATMOSPHERE || TransportSettings.SKY) {
                table.put(header + 1, AtmosphereTables.append(table, TransportSettings.ATMOSPHERE))
            }
            if (TransportSettings.SKY) {
                table.portals(header)
            }
            if (TransportSettings.PATH_MEDIA) {
                table.put(header + 9, TransportMedia.append(table, scene, directory, settings))
            }
            if (TransportSettings.SPECTRAL) {
                table.put(header + 4, SpectralTables.append(table, directory.resolve("srgb.coeff")))
            }
            val result = Arrays.copyOf(scene, Math.addExact(scene.size, table.length))
            System.arraycopy(table.words, 0, result, scene.size, table.length)
            System.out.printf(
                "PRISM_TRANSPORT profile=%s extraMiB=%.2f portals=%d features=%s%n",
                TransportSettings.PROFILE,
                table.length / 262144.0,
                result[header + 3],
                TransportSettings.definitions()
                    .replace("#define PRISM_", "")
                    .replace("\n", " ")
                    .trim { it <= ' ' },
            )
            return result
        }

        @JvmStatic
        fun hasSubsurface(captured: IntArray): Boolean {
            val header = captured[captured.size - 5]
            return captured[header + 8] != 0
        }

        @JvmStatic
        fun mipLevels(width: Int, height: Int): Int =
            32 - Integer.numberOfLeadingZeros(Math.max(width, height) - 1)
    }
}
