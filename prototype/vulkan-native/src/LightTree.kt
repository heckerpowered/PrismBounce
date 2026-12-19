package prism.primary

import java.util.Arrays
import java.util.Comparator

/** Runtime supplement to PBE1. All pointers are word offsets into the scene buffer. */
class LightTree {
    private val data: IntArray
    private val mesh: Int
    private val emission: Int
    private val colors: Int
    private val reverse: Int
    private val aliases: Int
    private var next: Int = 0

    @JvmRecord
    private data class Light(
        val triangle: Int,
        val x: Float,
        val y: Float,
        val z: Float,
        val area: Float,
        val power: Float,
    ) {
        fun center(axis: Int): Float = if (axis == 0) x else (if (axis == 1) y else z)
    }

    private constructor(scene: IntArray) {
        mesh = 6 + 10 * scene[3]
        emission = 2 + scene[0] + scene[1]
        colors = emission + scene[emission + 4]
        val count = scene[emission + 3]
        val base = scene.size
        reverse = base + 3
        aliases = Math.addExact(reverse, if (count == 0) 0 else scene[4])
        next =
            Math.addExact(
                aliases,
                if (count == 0) 0 else Math.multiplyExact(3, scene[emission + 5]),
            )
        data =
            Arrays.copyOf(
                scene,
                Math.addExact(next, Math.multiplyExact(NODE_WORDS, Math.max(0, 2 * count - 1))),
            )
        if (count == 0) return
        val materials = data[emission + 1]
        val average = FloatArray(materials)
        for (i in 0 until materials) {
            val at = emission + 8 + 4 * i
            if (data[at + 3] != 0) {
                average[i] = buildAliases(data[at + 2], Math.multiplyExact(data[at], data[at + 1]))
            }
        }
        val gpu = TransportSettings.GPU_LIGHT_TREE
        val lights = if (gpu) null else arrayOfNulls<LightTree.Light>(count)
        data[base + 1] = reverse
        data[base + 2] = aliases
        for (i in 0 until count) {
            val triangle = data[emission + 8 + 4 * (materials + i)]
            if (triangle < 0 || triangle >= scene[4])
                throw IllegalArgumentException("Invalid PBE1 triangle")
            val at = mesh + 16 * triangle
            val area = area(at)
            val power = area * average[data[at + 15]]
            if (!(power > 0) || !java.lang.Float.isFinite(power))
                throw IllegalArgumentException("Invalid PBE1 emitter power")
            if (gpu) {
                // The upload carries only the ordered inputs. The first compute
                // dispatch replaces this scratch space with the actual hierarchy.
                data[next + 3 * i + 1] = triangle
                put(next + 3 * i + 2, average[data[at + 15]])
            } else {
                lights!![i] =
                    Light(triangle, center(at), center(at + 1), center(at + 2), area, power)
            }
        }
        data[base] = if (gpu) next else build(lights!!, 0, count, 0)
        if (!gpu) {
            System.out.printf("PRISM_LIGHT_TREE build=cpu emitters=%d%n", count)
        }
    }

    private fun get(i: Int): Float = java.lang.Float.intBitsToFloat(data[i])

    private fun put(i: Int, value: Float) {
        data[i] = java.lang.Float.floatToRawIntBits(value)
    }

    private fun center(i: Int): Float = (get(i) + get(i + 3) + get(i + 6)) / 3

    private fun area(i: Int): Float {
        val x = (get(i + 3) - get(i)).toDouble()
        val y = (get(i + 4) - get(i + 1)).toDouble()
        val z = (get(i + 5) - get(i + 2)).toDouble()
        val u = (get(i + 6) - get(i)).toDouble()
        val v = (get(i + 7) - get(i + 1)).toDouble()
        val w = (get(i + 8) - get(i + 2)).toDouble()
        return (0.5 * Math.hypot(Math.hypot(y * w - z * v, z * u - x * w), x * v - y * u)).toFloat()
    }

    // Each column stores its acceptance probability, alternate texel and original
    // density relative to a uniform UV sample. The latter also evaluates BSDF hits.
    private fun buildAliases(start: Int, count: Int): Float {
        val base = aliases + 3 * start
        val weights = DoubleArray(count)
        var sum = 0.0
        for (i in 0 until count) {
            val p = colors + 4 * (start + i)
            weights[i] = 0.2126 * get(p) + 0.7152 * get(p + 1) + 0.0722 * get(p + 2)
            sum += weights[i]
        }
        if (!(sum > 0) || !java.lang.Double.isFinite(sum))
            throw IllegalArgumentException("Invalid emission texture")
        val stack = IntArray(count)
        var small = 0
        var large = count
        for (i in 0 until count) {
            weights[i] *= count / sum
            put(base + 3 * i + 2, weights[i].toFloat())
            if (weights[i] < 1) {
                stack[small++] = i
            } else {
                stack[--large] = i
            }
        }
        while (small > 0 && large < count) {
            val a = stack[--small]
            val b = stack[large++]
            put(base + 3 * a, weights[a].toFloat())
            data[base + 3 * a + 1] = b
            weights[b] -= 1 - weights[a]
            if (weights[b] < 1) {
                stack[small++] = b
            } else {
                stack[--large] = b
            }
        }
        while (small > 0) {
            put(base + 3 * stack[--small], 1f)
        }
        while (large < count) {
            put(base + 3 * stack[large++], 1f)
        }
        return (sum / count).toFloat()
    }

    private fun build(lights: Array<Light?>, begin: Int, end: Int, parent: Int): Int {
        val node = next
        next += NODE_WORDS
        data[node + 7] = parent
        if (end - begin == 1) {
            val light = lights[begin]
            val at = mesh + 16 * light!!.triangle
            for (a in 0 until 3) {
                val x = get(at + a)
                val y = get(at + 3 + a)
                val z = get(at + 6 + a)
                put(node + a, Math.min(x, Math.min(y, z)))
                put(node + 4 + a, Math.max(x, Math.max(y, z)))
            }
            put(node + 3, light.power)
            data[node + 10] = light.triangle
            put(node + 11, 1 / light.area)
            data[reverse + light.triangle] = node
            return node
        }
        var axis = 0
        var longest = (-1).toFloat()
        for (a in 0 until 3) {
            var lo = Float.POSITIVE_INFINITY
            var hi = Float.NEGATIVE_INFINITY
            for (i in begin until end) {
                val value = lights[i]!!.center(a)
                lo = Math.min(lo, value)
                hi = Math.max(hi, value)
            }
            if (hi - lo > longest) {
                longest = hi - lo
                axis = a
            }
        }
        val split = axis
        Arrays.sort(
            lights,
            begin,
            end,
            Comparator.comparingDouble({ light -> light!!.center(split).toDouble() }),
        )
        val middle = (begin + end) ushr 1
        val left = build(lights, begin, middle, node)
        val right = build(lights, middle, end, node)
        data[node + 8] = left
        data[node + 9] = right
        for (a in 0 until 3) {
            put(node + a, Math.min(get(left + a), get(right + a)))
            put(node + 4 + a, Math.max(get(left + 4 + a), get(right + 4 + a)))
        }
        put(node + 3, get(left + 3) + get(right + 3))
        return node
    }

    companion object {
        private const val NODE_WORDS: Int = 12

        @JvmStatic fun append(scene: IntArray): IntArray = LightTree(scene).data
    }
}
