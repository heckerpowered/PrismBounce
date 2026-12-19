package prism.primary

import java.io.*
import java.nio.file.*
import java.util.Arrays

/** One static XZ tile of the default 26.3 Overworld. Heights are absolute block Y. */
@JvmRecord
data class TerrainField(
    val seed: Long,
    val x: Int,
    val z: Int,
    val pitch: Int,
    val cells: Int,
    val maskOffset: Int,
    val words: IntArray,
) {
    private fun span(): Int = cells * pitch

    companion object {
        @Throws(IOException::class)
        @JvmStatic
        fun load(file: Path): TerrainField {
            DataInputStream(BufferedInputStream(Files.newInputStream(file))).use { `in` ->
                if (`in`.readInt() != 0x50465431) throw IOException("expected a PFT1 terrain file")
                val seed = java.lang.Long.reverseBytes(`in`.readLong())
                val x = read(`in`)
                val z = read(`in`)
                val pitch = read(`in`)
                val cells = read(`in`)
                val minY = read(`in`)
                val height = read(`in`)
                if (
                    pitch <= 0 ||
                        pitch > 4096 ||
                        (pitch and (pitch - 1)) != 0 ||
                        cells < 1 ||
                        cells > 1024 ||
                        (cells and (cells - 1)) != 0 ||
                        x % pitch != 0 ||
                        z % pitch != 0 ||
                        minY != -64 ||
                        height != 384 ||
                        x < -30_000_000 ||
                        z < -30_000_000 ||
                        x.toLong() + pitch * cells > 30_000_000 ||
                        z.toLong() + pitch * cells > 30_000_000
                )
                    throw IOException("unsupported PFT1 tile dimensions or alignment")
                val leaf = (cells * cells - 1) / 3
                val offset = leaf + cells * cells
                val words = IntArray(offset + 12 * cells * cells)
                for (c in 0 until cells * cells) {
                    var lo = 384
                    var hi = 0
                    for (w in 0 until 12) {
                        val bits = read(`in`)
                        words[offset + c * 12 + w] = bits
                        if (bits != 0) {
                            lo = Math.min(lo, 32 * w + Integer.numberOfTrailingZeros(bits))
                            hi = 32 * (w + 1) - Integer.numberOfLeadingZeros(bits)
                        }
                    }
                    if (hi > 0) {
                        words[leaf + c] = ((hi shl 16) or lo)
                    }
                }
                if (`in`.read() != -1) throw IOException("trailing bytes in PFT1 file")
                var width = cells / 2
                while (width > 0) {
                    val base = (width * width - 1) / 3
                    val childBase = base + width * width
                    for (iz in 0 until width) {
                        for (ix in 0 until width) {
                            var lo = 384
                            var hi = 0
                            for (dz in 0 until 2) {
                                for (dx in 0 until 2) {
                                    val r =
                                        words[childBase + (2 * iz + dz) * (2 * width) + 2 * ix + dx]
                                    if (r != 0) {
                                        lo = Math.min(lo, r and 65535)
                                        hi = Math.max(hi, r ushr 16)
                                    }
                                }
                            }
                            if (hi > 0) {
                                words[base + iz * width + ix] = ((hi shl 16) or lo)
                            }
                        }
                    }
                    width /= 2
                }
                return TerrainField(seed, x, z, pitch, cells, offset, words)
            }
        }

        @Throws(IOException::class)
        private fun read(`in`: DataInputStream): Int = Integer.reverseBytes(`in`.readInt())

        /** Finest first. Each successive tile owns only the ring outside its predecessor. */
        @Throws(IOException::class)
        @JvmStatic
        fun append(
            scene: IntArray,
            paths: String?,
            seed: Long?,
            ox: Double,
            oy: Double,
            oz: Double,
        ): IntArray {
            if (paths == null) return scene
            if (seed == null) throw IOException("Far terrain needs an Overworld seed")
            val files = java.util.regex.Pattern.compile(",").split(paths, -1)
            val levels = arrayOfNulls<TerrainField>(files.size)
            var length = Math.addExact(scene.size, 1 + levels.size)
            for (i in 0 until files.size) {
                val tile = load(Path.of(files[i].trim(Character::isWhitespace)))
                if (tile.seed != seed) throw IOException("PFT1 seed mismatch")
                if (
                    i == 0 &&
                        files.size > 1 &&
                        scene[3] > 0 &&
                        (tile.x - ox > java.lang.Float.intBitsToFloat(scene[6]) ||
                            tile.z - oz > java.lang.Float.intBitsToFloat(scene[8]) ||
                            tile.x + tile.span() - ox < java.lang.Float.intBitsToFloat(scene[9]) ||
                            tile.z + tile.span() - oz < java.lang.Float.intBitsToFloat(scene[11]))
                )
                    throw IOException("The finest nested field must enclose the native footprint")
                if (i > 0) {
                    val inner = levels[i - 1]!!
                    if (
                        tile.pitch <= inner.pitch ||
                            tile.x > inner.x ||
                            tile.z > inner.z ||
                            tile.x + tile.span() < inner.x + inner.span() ||
                            tile.z + tile.span() < inner.z + inner.span()
                    )
                        throw IOException("Far terrain levels must be nested with increasing pitch")
                }
                levels[i] = tile
                length = Math.addExact(length, 6 + tile.words.size)
            }
            val result = Arrays.copyOf(scene, length)
            val base = scene.size
            var at = base + 1 + levels.size
            result[base] = levels.size
            for (i in 0 until levels.size) {
                val tile = levels[i]!!
                result[base + 1 + i] = at
                result[at++] = java.lang.Float.floatToRawIntBits((tile.x - ox).toFloat())
                result[at++] = java.lang.Float.floatToRawIntBits((-oy).toFloat())
                result[at++] = java.lang.Float.floatToRawIntBits((tile.z - oz).toFloat())
                result[at++] = tile.cells
                result[at++] = tile.pitch
                result[at++] = tile.maskOffset
                System.arraycopy(tile.words, 0, result, at, tile.words.size)
                at += tile.words.size
            }
            return result
        }
    }
}
