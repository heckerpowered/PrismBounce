package prism.primary

import java.util.ArrayList

/** Non-overlapping film tiles, each read with a centered convolution halo. */
@JvmRecord
data class FogGlowTilePlan(val fft: Int, val radius: Int, val tiles: List<Tile>) {
    @JvmRecord data class Tile(val x: Int, val y: Int, val width: Int, val height: Int)

    companion object {
        @JvmStatic
        fun over(width: Int, height: Int, fft: Int, radius: Int): FogGlowTilePlan {
            val span = fft - 2 * radius
            if (width <= 0 || height <= 0 || span <= 0 || radius < 0)
                throw IllegalArgumentException("Invalid Fog Glow tile extent")
            val columns = 1 + (width - 1) / span
            val rows = 1 + (height - 1) / span
            val tiles = ArrayList<Tile>(Math.multiplyExact(columns, rows))
            for (row in 0 until rows) {
                for (column in 0 until columns) {
                    val x = column * span
                    val y = row * span
                    tiles.add(Tile(x, y, Math.min(span, width - x), Math.min(span, height - y)))
                }
            }
            return FogGlowTilePlan(fft, radius, java.util.List.copyOf(tiles))
        }
    }
}
