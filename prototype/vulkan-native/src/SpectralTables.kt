package prism.primary

import java.io.IOException
import java.nio.file.Files
import java.nio.file.Path

/**
 * RGB2Spec sigmoid polynomials. Use a supplied sRGB SPEC model, or fit a small table against the
 * same observer that integrates the wavelength packets.
 */
object SpectralTables {
    private const val OBSERVER: Int = 81

    // 380..780 nm, endpoints included
    @Throws(IOException::class)
    @JvmStatic
    fun append(table: TransportTables, model: Path): Int {
        val header = table.reserve(3)
        val response = observer()
        val start = table.reserve(3 * OBSERVER)
        table.put(header, start)
        for (i in 0 until OBSERVER) {
            for (c in 0 until 3) {
                table.putFloat(start + 3 * i + c, response[i][c])
            }
        }
        if (Files.isRegularFile(model)) {
            read(table, header, model)
        } else {
            fit(table, header, response)
        }
        return header
    }

    @Throws(IOException::class)
    private fun read(table: TransportTables, header: Int, path: Path) {
        java.io.DataInputStream(java.io.BufferedInputStream(Files.newInputStream(path))).use { input
            ->
            if (input.readInt() != 0x53504543) throw IOException("Expected RGB2Spec SPEC header")
            val n = Integer.reverseBytes(input.readInt())
            if (n < 2 || n > 128) throw IOException("Invalid RGB2Spec resolution")
            val count = n + 9 * n * n * n
            val address = table.reserve(count)
            table.put(header + 1, n)
            table.put(header + 2, address)
            var previous = (-1).toFloat()
            for (i in 0 until count) {
                val word = Integer.reverseBytes(input.readInt())
                val x = java.lang.Float.intBitsToFloat(word)
                if (!java.lang.Float.isFinite(x) || (i < n && (x < 0 || x > 1 || x <= previous)))
                    throw IOException("Invalid RGB2Spec table")
                table.put(address + i, word)
                previous = x
            }
        }
    }

    // Asymmetric Gaussian approximation to the 1931 observer (Wyman et al.).
    private fun bell(nm: Double, center: Double, left: Double, right: Double): Double {
        val t = (nm - center) * (if (nm < center) left else right)
        return Math.exp(-0.5 * t * t)
    }

    private fun observer(): Array<DoubleArray> {
        val result = Array(OBSERVER) { DoubleArray(3) }
        val white = DoubleArray(3)
        for (i in 0 until OBSERVER) {
            val nm = (380 + 5 * i).toDouble()
            val x =
                1.056 * bell(nm, 599.8, 0.0264, 0.0323) + 0.362 * bell(nm, 442.0, 0.0624, 0.0374) -
                    0.065 * bell(nm, 501.1, 0.049, 0.0382)
            val y =
                0.821 * bell(nm, 568.8, 0.0213, 0.0247) + 0.286 * bell(nm, 530.9, 0.0613, 0.0322)
            val z =
                1.217 * bell(nm, 437.0, 0.0845, 0.0278) + 0.681 * bell(nm, 459.0, 0.0385, 0.0725)
            val daylight = Math.pow(560 / nm, 5.0) / Math.expm1(1.4387769e7 / (nm * 6504))
            val rgb = result[i]
            rgb[0] = daylight * (3.2406 * x - 1.5372 * y - 0.4986 * z)
            rgb[1] = daylight * (-0.9689 * x + 1.8758 * y + 0.0415 * z)
            rgb[2] = daylight * (0.0557 * x - 0.2040 * y + 1.0570 * z)
            for (c in 0 until 3) {
                white[c] += rgb[c] * (if (i == 0 || i == OBSERVER - 1) 0.5 else 1.0)
            }
        }
        for (row in result) {
            for (c in 0 until 3) {
                row[c] *= (OBSERVER - 1) / white[c]
            }
        }
        return result
    }

    private fun fit(table: TransportTables, header: Int, observer: Array<DoubleArray>) {
        val n = 12
        val start = table.reserve(n + 9 * n * n * n)
        table.put(header + 1, n)
        table.put(header + 2, start)
        for (k in 0 until n) {
            val v = k / (n - 1).toDouble()
            val peak = v * v * (3 - 2 * v)
            table.putFloat(start + k, peak)
            for (axis in 0 until 3) {
                for (y in 0 until n) {
                    for (x in 0 until n) {
                        val target = DoubleArray(3)
                        target[axis] = peak
                        target[(axis + 1) % 3] = peak * x / (n - 1)
                        target[(axis + 2) % 3] = peak * y / (n - 1)
                        val p = solve(target, observer)
                        val offset = start + n + 3 * (((axis * n + k) * n + y) * n + x)
                        // Convert the well-conditioned [-1,1] fit to nanometres.
                        val a = p[0] / 40000
                        val b = p[1] / 200
                        table.putFloat(offset, a)
                        table.putFloat(offset + 1, b - 1160 * a)
                        table.putFloat(offset + 2, p[2] + 580 * (580 * a - b))
                    }
                }
            }
        }
    }

    private fun solve(target: DoubleArray, observer: Array<DoubleArray>): DoubleArray {
        val p = DoubleArray(3)
        val j = Array(3) { DoubleArray(4) }
        for (iteration in 0 until 16) {
            for (c in 0 until 3) {
                java.util.Arrays.fill(j[c], 0.0)
                j[c][3] = target[c]
            }
            for (k in 0 until OBSERVER) {
                val u = (k - 40) / 40.0
                val t = (p[0] * u + p[1]) * u + p[2]
                val f = 1 / Math.sqrt(1 + t * t)
                val weight = (if (k == 0 || k == OBSERVER - 1) 0.5 else 1.0) / (OBSERVER - 1)
                for (c in 0 until 3) {
                    val response = observer[k][c] * weight
                    val d = 0.5 * response * f * f * f
                    j[c][0] += d * u * u
                    j[c][1] += d * u
                    j[c][2] += d
                    j[c][3] -= 0.5 * response * (1 + t * f)
                }
            }
            if (Math.abs(j[0][3]) + Math.abs(j[1][3]) + Math.abs(j[2][3]) < 0.00005) break
            for (i in 0 until 3) {
                for (k in i + 1 until 3) {
                    if (Math.abs(j[k][i]) > Math.abs(j[i][i])) {
                        val swap = j[k]
                        j[k] = j[i]
                        j[i] = swap
                    }
                }
                val pivot = j[i][i]
                if (Math.abs(pivot) < 1.0e-12) return p
                for (k in i until 4) {
                    j[i][k] /= pivot
                }
                for (row in 0 until 3) {
                    if (row != i) {
                        val factor = j[row][i]
                        for (k in i until 4) {
                            j[row][k] -= factor * j[i][k]
                        }
                    }
                }
            }
            val norm = Math.max(Math.abs(j[0][3]), Math.max(Math.abs(j[1][3]), Math.abs(j[2][3])))
            for (k in 0 until 3) {
                p[k] += j[k][3] / Math.max(1.0, norm / 12)
            }
        }
        return p
    }
}
