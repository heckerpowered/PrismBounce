package prism.primary

/**
 * Static light proposals appended to the GPU copy of the captured scene. The first row samples the
 * PBE1 distribution. Each subsequent row samples that same distribution restricted to a cell and
 * its 26 neighbors.
 */
object EmitterGrid {
    private const val HEADER = 7 // Scale, minimum cell (xyz) and cell counts (xyz).
    private const val ROW_WORDS = 2 // Entry offset and reciprocal probability mass.
    private const val ENTRY_WORDS = 2 // Two 16-bit indices and one float threshold.
    private const val SCALE = 1.0f / 4
    private const val MAX_CELLS = 1 shl 18
    private const val MAX_LIGHTS = 1 shl 16

    /** An empty result leaves the shader on the global PBE1 CDF. */
    @JvmStatic
    fun build(scene: IntArray, availableWords: Long): IntArray {
        val emit = 2 + scene[0] + scene[1]
        val count = scene[emit + 3]
        if (count == 0 || count > MAX_LIGHTS) return IntArray(0)
        val records = emit + 8 + 4 * scene[emit + 1]
        val triangles = 6 + 10 * scene[3]
        val cells = IntArray(count * 3)
        val weights = DoubleArray(count)
        val low = IntArray(3) { Int.MAX_VALUE }
        val high = IntArray(3) { Int.MIN_VALUE }
        var previous = 0.0
        for (i in 0 until count) {
            val id = scene[records + 4 * i]
            if (id < 0 || id >= scene[4]) throw IllegalArgumentException("Bad PBE1 triangle")
            val cdf =
                if (i + 1 == count) 1.0 else Float.fromBits(scene[records + 4 * i + 1]).toDouble()
            if (!(cdf >= previous && cdf <= 1)) return IntArray(0)
            weights[i] = cdf - previous
            previous = cdf
            // The shader uses the same captured vertex to classify a BSDF hit.
            for (axis in 0 until 3) {
                val value = Float.fromBits(scene[triangles + 16 * id + axis])
                if (!value.isFinite() || Math.abs(value) > 1.0e8f) return IntArray(0)
                val cell = (Math.floor((value * SCALE).toDouble())).toInt()
                cells[3 * i + axis] = cell
                low[axis] = Math.min(low[axis], cell - 1)
                high[axis] = Math.max(high[axis], cell + 1)
            }
        }
        val size = IntArray(3)
        var volume = 1
        for (axis in 0 until 3) {
            size[axis] = high[axis] - low[axis] + 1
            if (size[axis] > MAX_CELLS / volume) return IntArray(0)
            volume *= size[axis]
        }
        val first = HEADER + ROW_WORDS * (volume + 2)
        // global row, local rows and sentinel
        val words = first + ENTRY_WORDS * 28 * count
        if (words > availableWords) return IntArray(0)
        val grid = IntArray(words)
        grid[0] = SCALE.toBits()
        System.arraycopy(low, 0, grid, 1, 3)
        System.arraycopy(size, 0, grid, 4, 3)
        grid[HEADER] = first
        for (i in 0 until count) {
            grid[first + ENTRY_WORDS * i] = i
        }
        val cursor = IntArray(volume)
        distribute(null, cursor, cells, low, size)
        var next = first + ENTRY_WORDS * count
        for (i in 0 until volume) {
            val n = cursor[i]
            cursor[i] = next
            grid[HEADER + ROW_WORDS * (i + 1)] = cursor[i]
            next += ENTRY_WORDS * n
        }
        grid[HEADER + ROW_WORDS * (volume + 1)] = next
        distribute(grid, cursor, cells, low, size)
        val probabilities = DoubleArray(count)
        val stack = IntArray(count)
        for (i in 0..volume) {
            buildAliasRow(grid, HEADER + ROW_WORDS * i, weights, probabilities, stack)
        }
        return grid
    }

    // First count the entries, then fill each row without allocating a list per cell.

    private fun distribute(
        grid: IntArray?,
        cursor: IntArray,
        cells: IntArray,
        low: IntArray,
        size: IntArray,
    ) {
        for (i in 0 until cells.size / 3) {
            val x = cells[3 * i] - low[0]
            val y = cells[3 * i + 1] - low[1]
            val z = cells[3 * i + 2] - low[2]
            for (dz in -1..1) {
                for (dy in -1..1) {
                    val row = x + size[0] * (y + dy + size[1] * (z + dz))
                    for (cell in row - 1..row + 1) {
                        if (grid == null) {
                            cursor[cell]++
                        } else {
                            grid[cursor[cell]] = i
                            cursor[cell] += ENTRY_WORDS
                        }
                    }
                }
            }
        }
    }

    private fun buildAliasRow(
        grid: IntArray,
        row: Int,
        weights: DoubleArray,
        q: DoubleArray,
        stack: IntArray,
    ) {
        val start = grid[row]
        val end = grid[row + ROW_WORDS]
        var total = 0.0
        for (slot in start until end step ENTRY_WORDS) {
            total += weights[grid[slot]]
        }
        if (total <= 0) return
        grid[row + 1] = (1 / total).toFloat().toBits()
        // Walker alias sampling. Small and large columns occupy opposite ends
        // of the scratch array. Fill each small column with part of a large one.
        val n = (end - start) / ENTRY_WORDS
        var small = 0
        var large = n
        for (j in 0 until n) {
            q[j] = n * weights[grid[start + ENTRY_WORDS * j]] / total
            if (q[j] < 1) {
                stack[small++] = j
            } else {
                stack[--large] = j
            }
        }
        while (small > 0 && large < n) {
            val a = stack[--small]
            val b = stack[large++]
            val slot = start + ENTRY_WORDS * a
            grid[slot] = grid[slot] or (grid[start + ENTRY_WORDS * b] shl 16)
            grid[slot + 1] = q[a].toFloat().toBits()
            q[b] -= 1 - q[a]
            if (q[b] < 1) {
                stack[small++] = b
            } else {
                stack[--large] = b
            }
        }
        for (j in 0 until small) {
            grid[start + ENTRY_WORDS * stack[j] + 1] = 1f.toBits()
        }
        for (j in large until n) {
            grid[start + ENTRY_WORDS * stack[j] + 1] = 1f.toBits()
        }
    }
}
