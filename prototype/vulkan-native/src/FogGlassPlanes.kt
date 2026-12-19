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
        val optics: Int,
        val nx: Double,
        val ny: Double,
        val nz: Double,
        val offset: Double,
    )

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
        val representatives = ArrayList<Int>()
        val byPlane = HashMap<Plane, Int>()
        var planeIds: IntArray? = null
        for (i in 0 until triangles) {
            val at = triangleBase + 16 * i
            val material = scene[at + 15]
            if (material < 0 || material >= scene[materialBase + 1])
                throw IllegalArgumentException("Triangle references an unknown MTL1 material")
            val optics = scene[materialBase + 4 + 8 * material + 7]
            if (optics == 0) continue
            if ((optics ushr 24) == 0) throw IllegalArgumentException("Invalid MTL1 glass IOR")
            val plane = plane(scene, at, optics)
            if (plane == null) continue
            if (planeIds == null) {
                planeIds = IntArray(triangles)
            }
            var id = byPlane.get(plane)
            if (id == null) {
                representatives.add(i)
                id = representatives.size
                // zero identifies the direct connection
                byPlane.put(plane, id)
            }
            planeIds[i] = id
        }
        val words = Math.addExact(1 + representatives.size, if (planeIds == null) 0 else triangles)
        val out = Arrays.copyOf(scene, Math.addExact(scene.size, words))
        var at = scene.size
        out[at++] = representatives.size
        for (triangle in representatives) {
            out[at++] = triangle
        }
        if (planeIds != null) {
            System.arraycopy(planeIds, 0, out, at, triangles)
        }
        return out
    }

    private fun plane(scene: IntArray, at: Int, optics: Int): Plane? {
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
        return Plane(optics, nx + 0.0, ny + 0.0, nz + 0.0, (nx * x + ny * y + nz * z) + 0.0)
    }
}
