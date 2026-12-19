package prism.primary

import java.io.IOException
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.file.Files
import java.nio.file.NoSuchFileException
import java.nio.file.Path
import java.security.MessageDigest
import java.security.NoSuchAlgorithmException
import java.util.ArrayList
import java.util.Arrays
import java.util.HashMap

/** Index captured optical interfaces by oriented support plane for manifold light sampling. */
object FogGlassPlanes {
    @JvmRecord
    private data class Plane(
        val mediumKey: Int,
        val nx: Double,
        val ny: Double,
        val nz: Double,
        val offset: Double,
    )

    @JvmRecord private data class TrianglePlane(val key: Plane, val area: Double)

    private class Support {
        @JvmField val id: Int
        @JvmField val triangle: Int
        @JvmField var area: Double = 0.0

        constructor(id: Int, triangle: Int) {
            this.id = id
            this.triangle = triangle
        }
    }

    /**
     * Read optional optical measurements after the hardware layout has checked the original MTL1.
     */
    @Throws(IOException::class)
    @JvmStatic
    fun applyOpticalSidecar(scene: Path, materials: ByteArray) {
        var data: ByteArray
        try {
            data = Files.readAllBytes(scene.resolve("fog-optics.bin"))
        } catch (absent: NoSuchFileException) {
            return
        }
        val source = ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN)
        val target = ByteBuffer.wrap(materials).order(ByteOrder.LITTLE_ENDIAN)
        if (materials.size < 16 || data.size < 40 || source.getInt() != 0x314f4746)
            throw IOException("Invalid FGO1 material optics")
        val count = source.getInt()
        if (
            count < 0 ||
                count != target.getInt(4) ||
                data.size.toLong() != 40L + 4L * count ||
                materials.size < 16L + 32L * count
        )
            throw IOException("FGO1 material count differs from MTL1")
        val expected = ByteArray(32)
        source.get(expected)
        try {
            if (
                !MessageDigest.isEqual(
                    expected,
                    MessageDigest.getInstance("SHA-256").digest(materials),
                )
            )
                throw IOException("fog-optics.bin belongs to different materials.mtl bytes")
        } catch (impossible: NoSuchAlgorithmException) {
            throw AssertionError(impossible)
        }
        for (i in 0 until count) {
            target.putInt(16 + 32 * i + 28, source.getInt())
        }
    }

    @JvmStatic
    fun append(scene: IntArray): IntArray {
        val materialBase = 2 + scene[0]
        val triangles = scene[4]
        val triangleBase = 6 + 10 * scene[3]
        val supports = ArrayList<Support>()
        val byPlane = HashMap<Plane, Support>()
        var planeIds: IntArray? = null
        val bounds =
            floatArrayOf(
                Float.POSITIVE_INFINITY,
                Float.POSITIVE_INFINITY,
                Float.POSITIVE_INFINITY,
                Float.NEGATIVE_INFINITY,
                Float.NEGATIVE_INFINITY,
                Float.NEGATIVE_INFINITY,
            )
        for (i in 0 until triangles) {
            val at = triangleBase + 16 * i
            val material = scene[at + 15]
            if (material < 0 || material >= scene[materialBase + 1])
                throw IllegalArgumentException("Triangle references an unknown MTL1 material")
            val optics = scene[materialBase + 4 + 8 * material + 7]
            if (optics == 0) continue
            if ((optics ushr 24) == 0) throw IllegalArgumentException("Invalid MTL1 glass IOR")
            // The support's representative also identifies its volume. Two
            // coplanar materials can share IOR and tint but scatter differently.
            val plane = plane(scene, at, if (TransportSettings.PATH_MEDIA) material else optics)
            if (plane == null) continue
            if (planeIds == null) {
                planeIds = IntArray(triangles)
            }
            var support = byPlane.get(plane.key)
            if (support == null) {
                support = Support(supports.size + 1, i)
                // zero identifies a direct connection
                supports.add(support)
                byPlane.put(plane.key, support)
            }
            planeIds[i] = support.id
            if (TransportSettings.REALTIME) {
                for (k in 0 until 9) {
                    val axis = k % 3
                    val value = java.lang.Float.intBitsToFloat(scene[at + k])
                    bounds[axis] = Math.min(bounds[axis], value)
                    bounds[axis + 3] = Math.max(bounds[axis + 3], value)
                }
                support.area += plane.area
            }
        }
        var words = Math.addExact(1 + supports.size, if (planeIds == null) 0 else triangles)
        if (TransportSettings.REALTIME && !supports.isEmpty()) {
            words = Math.addExact(words, 7 + supports.size)
        }
        val out = Arrays.copyOf(scene, Math.addExact(scene.size, words))
        var at = scene.size
        out[at++] = supports.size
        for (support in supports) {
            out[at++] = support.triangle
        }
        if (planeIds != null) {
            System.arraycopy(planeIds, 0, out, at, triangles)
        }
        if (TransportSettings.REALTIME && !supports.isEmpty()) {
            // Only the realtime shader consumes the six bounds and the N+1
            // normalized CDF entries after the existing triangle-to-plane map.
            at += triangles
            for (value in bounds) {
                out[at++] = java.lang.Float.floatToRawIntBits(value)
            }
            var total = 0.0
            for (support in supports) {
                total += support.area
            }
            var sum = 0.0
            out[at++] = 0
            for (i in 0 until supports.size) {
                sum += supports.get(i).area
                val probability = 0.75 * sum / total + 0.25 * (i + 1) / supports.size
                out[at++] = java.lang.Float.floatToRawIntBits(probability.toFloat())
            }
        }
        return out
    }

    // For axial panes with IOR above sqrt(2), every perpendicular exit
    // would cause total internal reflection. Test the representative of each plane.
    fun onlyParallelTransmission(scene: IntArray): Boolean {
        val table = scene[scene.size - 4]
        val triangles = 6 + 10 * scene[3]
        for (i in 1..scene[table]) {
            val at = triangles + 16 * scene[table + i]
            val descriptor = 2 + scene[0] + 4 + 8 * scene[at + 15]
            if ((scene[descriptor + 7] ushr 24) < 42) return false
            val axial =
                (at..at + 2).any { scene[it] == scene[it + 3] && scene[it] == scene[it + 6] }
            if (!axial) return false
        }
        return true
    }

    private fun plane(scene: IntArray, at: Int, mediumKey: Int): TrianglePlane? {
        val x = (java.lang.Float.intBitsToFloat(scene[at])).toDouble()
        val y = (java.lang.Float.intBitsToFloat(scene[at + 1])).toDouble()
        val z = (java.lang.Float.intBitsToFloat(scene[at + 2])).toDouble()
        val ux = java.lang.Float.intBitsToFloat(scene[at + 3]) - x
        val uy = java.lang.Float.intBitsToFloat(scene[at + 4]) - y
        val uz = java.lang.Float.intBitsToFloat(scene[at + 5]) - z
        val vx = java.lang.Float.intBitsToFloat(scene[at + 6]) - x
        val vy = java.lang.Float.intBitsToFloat(scene[at + 7]) - y
        val vz = java.lang.Float.intBitsToFloat(scene[at + 8]) - z
        var nx = uy * vz - uz * vy
        var ny = uz * vx - ux * vz
        var nz = ux * vy - uy * vx
        val length = Math.sqrt(nx * nx + ny * ny + nz * nz)
        if (!(length > 0) || !java.lang.Double.isFinite(length)) return null
        nx /= length
        ny /= length
        nz /= length
        // Canonicalize signed zero. Distinct keys remain disjoint through triangle IDs,
        // including when rounding splits a nearly coplanar pair into separate supports.
        val key = Plane(mediumKey, nx + 0.0, ny + 0.0, nz + 0.0, (nx * x + ny * y + nz * z) + 0.0)
        return TrianglePlane(key, 0.5 * length)
    }
}
