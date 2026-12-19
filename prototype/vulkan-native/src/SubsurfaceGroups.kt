package prism.primary

/**
 * Connected components of the scattering faces in a static PBM1 mesh. A shared edge must match at
 * both ends, irrespective of vertex order or UV seams. Coincident corners alone do not couple
 * neighboring objects.
 */
class SubsurfaceGroups {
    private val scene: IntArray
    private val triangles: Int
    private val parent: IntArray

    private constructor(scene: IntArray) {
        this.scene = scene
        triangles = 6 + 10 * scene[3]
        parent = IntArray(scene[4])
    }

    private fun index(table: TransportTables, scattering: BooleanArray): Int {
        var count = 0
        for (i in 0 until parent.size) {
            if (scattering[scene[triangles + 16 * i + 15]]) {
                parent[i] = -1
                count++
            }
        }
        if (count == 0) return 0
        // Use references into PBM1 for the edge keys. Three edges per face,
        // with load factor bounded by 3/4 even on a completely open mesh.
        val capacity =
            Math.multiplyExact(2, Integer.highestOneBit(Math.multiplyExact(count, 4) - 1))
        val edges = IntArray(capacity)
        for (i in 0 until parent.size) {
            if (!scattering[scene[triangles + 16 * i + 15]]) continue
            for (k in 0 until 3) {
                addEdge(edges, i, k)
            }
        }
        val base = table.reserve(parent.size)
        for (i in 0 until parent.size) {
            if (scattering[scene[triangles + 16 * i + 15]]) {
                table.put(base + i, root(i) + 1)
            }
        }
        return base
    }

    private fun coordinate(address: Int): Int {
        val bits = scene[address]
        return if (bits == Integer.MIN_VALUE) 0 else bits
        // -0 and +0 denote the same vertex.
    }

    private fun sameVertex(a: Int, b: Int): Boolean =
        coordinate(a) == coordinate(b) &&
            coordinate(a + 1) == coordinate(b + 1) &&
            coordinate(a + 2) == coordinate(b + 2)

    private fun vertexHash(address: Int): Int {
        var key =
            (coordinate(address) xor Integer.rotateLeft(coordinate(address + 1), 11)) xor
                Integer.rotateLeft(coordinate(address + 2), 22)
        key = (key xor (key ushr 16)) * 0x7feb352d
        return key xor (key ushr 15)
    }

    private fun addEdge(edges: IntArray, triangle: Int, k: Int) {
        val at = triangles + 16 * triangle
        val material = scene[at + 15]
        val a = at + 3 * k
        val b = at + 3 * ((k + 1) % 3)
        if (sameVertex(a, b)) return
        val key = (vertexHash(a) + vertexHash(b) + material) * 0x846ca68bu.toInt()
        val mask = edges.size - 1
        var slot = (key xor (key ushr 16)) and mask
        while (edges[slot] != 0) {
            val saved = edges[slot] - 1
            val other = saved / 3
            val first = triangles + 16 * other
            if (scene[first + 15] == material) {
                val c = first + 3 * (saved % 3)
                val d = first + 3 * ((saved + 1) % 3)
                if (
                    (sameVertex(a, c) && sameVertex(b, d)) || (sameVertex(a, d) && sameVertex(b, c))
                ) {
                    join(triangle, other)
                    return
                }
            }
            slot = ((slot + 1) and mask)
        }
        edges[slot] = 3 * triangle + k + 1
    }

    // Roots store the negative size of their component.
    private fun root(i: Int): Int {
        var i = i
        var r = i
        while (parent[r] >= 0) {
            r = parent[r]
        }
        while (i != r) {
            val next = parent[i]
            parent[i] = r
            i = next
        }
        return r
    }

    private fun join(a: Int, b: Int) {
        var x = root(a)
        var y = root(b)
        if (x == y) return
        if (parent[x] > parent[y]) {
            val swap = x
            x = y
            y = swap
        }
        parent[x] += parent[y]
        parent[y] = x
    }

    companion object {
        @JvmStatic
        fun append(table: TransportTables, scene: IntArray, scattering: BooleanArray): Int =
            SubsurfaceGroups(scene).index(table, scattering)
    }
}
