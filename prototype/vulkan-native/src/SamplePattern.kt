package prism.primary

import java.util.Arrays

object SamplePattern {
    // Both shader and RR use the same quantized pixel offset, with no matrix jitter in motion.
    @JvmStatic
    fun jitter(frame: Int): Int {
        var frame = frame
        val x = Integer.reverse(frame) ushr 16
        var y = 0.0
        var place = 1.0 / 3
        while (frame > 0) {
            y += (frame % 3) * place
            frame /= 3
            place /= 3.0
        }
        return x or ((y * 65536).toInt() shl 16)
    }

    @JvmStatic fun offset(component: Int): Float = ((component and 65535) + 0.5f) / 65536f - 0.5f

    // Progressive toroidal ranks. Repel samples in the same 2D slice and along
    // the same pixel's time axis, without coupling unrelated pixels across frames.
    @JvmStatic
    fun appendRanks(scene: IntArray): IntArray {
        val side = 16
        val pixels = side * side
        val count = pixels * side
        val result = Arrays.copyOf(scene, scene.size + count)
        val energy = DoubleArray(count)
        val kernel = DoubleArray(side)
        for (i in 0 until side) {
            val d = Math.min(i, side - i)
            kernel[i] = Math.exp(-d * d / 3.0)
        }
        for (rank in 0 until count) {
            var best = 0
            for (i in 1 until count) {
                if (energy[i] < energy[best]) {
                    best = i
                }
            }
            result[scene.size + best] = rank
            energy[best] = Double.POSITIVE_INFINITY
            val slice = best / pixels
            val pixel = best % pixels
            for (p in 0 until pixels) {
                val dx = Math.abs(p % side - pixel % side)
                val dy = Math.abs(p / side - pixel / side)
                energy[slice * pixels + p] += kernel[dx] * kernel[dy]
            }
            for (t in 0 until side) {
                energy[t * pixels + pixel] += kernel[Math.abs(t - slice)]
            }
        }
        return result
    }
}
