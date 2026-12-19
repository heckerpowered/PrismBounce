package prism.nativeemission

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.IntBuffer
import java.util.Objects

/**
 * Packs shader-visible words into the existing Vulkan scene SSBO, without another binding. Native
 * geometry is section data, not an installed game save. Input blobs stay caller-owned.
 */
class NativeEmissionSceneBuffer {
    private val words: IntArray

    private constructor(words: IntArray) {
        this.words = words
    }

    fun words(): IntBuffer = IntBuffer.wrap(words).asReadOnlyBuffer()

    fun emissionWordOffset(): Int = 2 + words[0] + words[1]

    fun trailerWordOffset(): Int {
        val e = emissionWordOffset()
        return e + words[e + 4] + 4 * words[e + 5]
    }

    companion object {
        private const val PBM1: Int = 0x314d4250
        private const val MTL1: Int = 0x314c544d
        private const val PBE1: Int = 0x31454250

        /**
         * Put words() into the mappable staging memory, then flush or submit as with the existing
         * scene SSBO. Geometry/material IDs must come from the same capture.
         */
        @JvmStatic
        fun pack(
            mesh: ByteArray,
            materials: ByteArray,
            emission: ByteArray,
            trailer: IntArray,
        ): NativeEmissionSceneBuffer {
            val m = words(mesh, PBM1, 4)
            val t = words(materials, MTL1, 4)
            val e = words(emission, PBE1, 8)
            Objects.requireNonNull(trailer, "trailer")
            val nodes = m.get(1)
            val tris = m.get(2)
            val mtls = m.get(3)
            val colorStart = e.get(4)
            val colors = e.get(5)
            val emitters = e.get(3)
            if (
                nodes < 0 ||
                    tris < 0 ||
                    mtls < 0 ||
                    colors < 0 ||
                    emitters < 0 ||
                    (m.remaining()).toLong() != 4L + 10L * nodes + 16L * tris ||
                    t.get(1) != mtls ||
                    (t.get(2)).toLong() != 4L + 8L * mtls ||
                    t.get(3) < 0 ||
                    (t.remaining()).toLong() != t.get(2) + (t.get(3)).toLong() ||
                    e.get(1) != mtls ||
                    e.get(2) != tris ||
                    emitters > tris ||
                    colorStart.toLong() != 8L + 4L * mtls + 4L * emitters + tris ||
                    (e.remaining()).toLong() != colorStart + 4L * colors ||
                    e.get(6) != 0 ||
                    e.get(7) != 0
            ) {
                throw IllegalArgumentException("Inconsistent PBM1/MTL1/PBE1 capture or offsets")
            }
            val out =
                IntArray(
                    Math.toIntExact(
                        2L + m.remaining() + t.remaining() + e.remaining() + trailer.size
                    )
                )
            out[0] = m.remaining()
            out[1] = t.remaining()
            val tAt = 2 + out[0]
            val eAt = tAt + out[1]
            val end = eAt + e.remaining()
            m.get(out, 2, out[0])
            t.get(out, tAt, out[1])
            e.get(out, eAt, end - eAt)
            System.arraycopy(trailer, 0, out, end, trailer.size)
            return NativeEmissionSceneBuffer(out)
        }

        private fun words(bytes: ByteArray, magic: Int, headerWords: Int): IntBuffer {
            Objects.requireNonNull(bytes, "blob")
            if ((bytes.size and 3) != 0 || bytes.size < 4 * headerWords)
                throw IllegalArgumentException("Invalid word alignment or truncated header")
            val words = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN).asIntBuffer()
            if (words.get(0) != magic) throw IllegalArgumentException("Unexpected blob magic")
            return words
        }
    }
}
