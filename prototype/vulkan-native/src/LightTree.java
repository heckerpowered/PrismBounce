package prism.primary;

import java.util.Arrays;
import java.util.Comparator;

/** Runtime supplement to PBE1. All pointers are word offsets into the scene buffer. */
final class LightTree {
    private static final int NODE_WORDS = 12;
    private final int[] data;
    private final int mesh, emission, colors, reverse, aliases;
    private int next;

    private record Light(int triangle, float x, float y, float z, float area, float power) {
        float center(int axis) { return axis == 0 ? x : axis == 1 ? y : z; }
    }

    static int[] append(int[] scene) {
        return new LightTree(scene).data;
    }

    private LightTree(int[] scene) {
        mesh = 6 + 10 * scene[3];
        emission = 2 + scene[0] + scene[1];
        colors = emission + scene[emission + 4];
        int count = scene[emission + 3];
        int base = scene.length;
        reverse = base + 3;
        aliases = Math.addExact(reverse, count == 0 ? 0 : scene[4]);
        next = Math.addExact(aliases, count == 0 ? 0 : Math.multiplyExact(3, scene[emission + 5]));
        data = Arrays.copyOf(scene, Math.addExact(next, Math.multiplyExact(NODE_WORDS, Math.max(0, 2*count - 1))));
        if (count == 0) return;
        int materials = data[emission + 1];
        float[] average = new float[materials];
        for (int i = 0; i < materials; i++) {
            int at = emission + 8 + 4*i;
            if (data[at+3] != 0) average[i] = buildAliases(data[at+2], Math.multiplyExact(data[at], data[at+1]));
        }
        boolean gpu = TransportSettings.GPU_LIGHT_TREE;
        Light[] lights = gpu ? null : new Light[count];
        data[base+1] = reverse;
        data[base+2] = aliases;
        for (int i = 0; i < count; i++) {
            int triangle = data[emission + 8 + 4*(materials+i)];
            if (triangle < 0 || triangle >= scene[4]) throw new IllegalArgumentException("Invalid PBE1 triangle");
            int at = mesh + 16*triangle;
            float area = area(at);
            float power = area * average[data[at+15]];
            if (!(power > 0) || !Float.isFinite(power)) throw new IllegalArgumentException("Invalid PBE1 emitter power");
            if (gpu) {
                // The upload carries only the ordered inputs. The first compute
                // dispatch replaces this scratch space with the actual hierarchy.
                data[next+3*i+1] = triangle;
                put(next+3*i+2, average[data[at+15]]);
            } else {
                lights[i] = new Light(triangle, center(at), center(at+1), center(at+2), area, power);
            }
        }
        data[base] = gpu ? next : build(lights, 0, count, 0);
        if (!gpu) System.out.printf("PRISM_LIGHT_TREE build=cpu emitters=%d%n", count);
    }

    private float get(int i) { return Float.intBitsToFloat(data[i]); }
    private void put(int i, float value) { data[i] = Float.floatToRawIntBits(value); }
    private float center(int i) { return (get(i) + get(i+3) + get(i+6)) / 3; }

    private float area(int i) {
        double x = get(i+3)-get(i), y = get(i+4)-get(i+1), z = get(i+5)-get(i+2);
        double u = get(i+6)-get(i), v = get(i+7)-get(i+1), w = get(i+8)-get(i+2);
        return (float)(0.5 * Math.hypot(Math.hypot(y*w-z*v, z*u-x*w), x*v-y*u));
    }

    // Each column stores its acceptance probability, alternate texel and original
    // density relative to a uniform UV sample. The latter also evaluates BSDF hits.
    private float buildAliases(int start, int count) {
        int base = aliases + 3*start;
        double[] weights = new double[count];
        double sum = 0;
        for (int i = 0; i < count; i++) {
            int p = colors + 4*(start+i);
            weights[i] = .2126*get(p) + .7152*get(p+1) + .0722*get(p+2);
            sum += weights[i];
        }
        if (!(sum > 0) || !Double.isFinite(sum)) throw new IllegalArgumentException("Invalid emission texture");
        int[] stack = new int[count];
        int small = 0, large = count;
        for (int i = 0; i < count; i++) {
            weights[i] *= count / sum;
            put(base+3*i+2, (float)weights[i]);
            if (weights[i] < 1) stack[small++] = i;
            else stack[--large] = i;
        }
        while (small > 0 && large < count) {
            int a = stack[--small], b = stack[large++];
            put(base+3*a, (float)weights[a]);
            data[base+3*a+1] = b;
            weights[b] -= 1 - weights[a];
            if (weights[b] < 1) stack[small++] = b;
            else stack[--large] = b;
        }
        while (small > 0) put(base+3*stack[--small], 1);
        while (large < count) put(base+3*stack[large++], 1);
        return (float)(sum/count);
    }

    private int build(Light[] lights, int begin, int end, int parent) {
        int node = next;
        next += NODE_WORDS;
        data[node+7] = parent;
        if (end-begin == 1) {
            Light light = lights[begin];
            int at = mesh + 16*light.triangle;
            for (int a = 0; a < 3; a++) {
                float x = get(at+a), y = get(at+3+a), z = get(at+6+a);
                put(node+a, Math.min(x, Math.min(y,z)));
                put(node+4+a, Math.max(x, Math.max(y,z)));
            }
            put(node+3, light.power);
            data[node+10] = light.triangle;
            put(node+11, 1/light.area);
            data[reverse+light.triangle] = node;
            return node;
        }
        int axis = 0;
        float longest = -1;
        for (int a = 0; a < 3; a++) {
            float lo = Float.POSITIVE_INFINITY, hi = Float.NEGATIVE_INFINITY;
            for (int i = begin; i < end; i++) {
                float value = lights[i].center(a);
                lo = Math.min(lo,value);
                hi = Math.max(hi,value);
            }
            if (hi-lo > longest) { longest = hi-lo; axis = a; }
        }
        int split = axis;
        Arrays.sort(lights, begin, end, Comparator.comparingDouble(light -> light.center(split)));
        int middle = (begin+end) >>> 1;
        int left = build(lights, begin, middle, node);
        int right = build(lights, middle, end, node);
        data[node+8] = left;
        data[node+9] = right;
        for (int a = 0; a < 3; a++) {
            put(node+a, Math.min(get(left+a), get(right+a)));
            put(node+4+a, Math.max(get(left+4+a), get(right+4+a)));
        }
        put(node+3, get(left+3) + get(right+3));
        return node;
    }
}
