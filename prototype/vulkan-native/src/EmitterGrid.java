package prism.primary;

import java.util.Arrays;

/**
 * Static light proposals appended to the GPU copy of the captured scene.
 * The first row samples the PBE1 distribution. Each subsequent row samples
 * that same distribution restricted to a cell and its 26 neighbors.
 */
final class EmitterGrid {
    private static final int HEADER = 7; // scale, minimum cell (xyz), cell counts (xyz)
    private static final int ROW_WORDS = 2; // entry offset, reciprocal probability mass
    private static final int ENTRY_WORDS = 2; // two 16-bit PBE1 indices and one full-precision probability
    private static final float SCALE = 1.0f / 4;
    private static final int MAX_CELLS = 1 << 18;
    private static final int MAX_LIGHTS = 1 << 16; // both indices are zero-based

    /** An empty result leaves the shader on the global PBE1 CDF. */
    static int[] build(int[] scene, long availableWords) {
        int emit = 2 + scene[0] + scene[1];
        int count = scene[emit + 3];
        if (count == 0 || count > MAX_LIGHTS) return new int[0];
        int records = emit + 8 + 4 * scene[emit + 1];
        int triangles = 6 + 10 * scene[3];
        int[] cells = new int[count * 3];
        double[] weights = new double[count];
        int[] low = new int[3], high = new int[3];
        Arrays.fill(low, Integer.MAX_VALUE);
        Arrays.fill(high, Integer.MIN_VALUE);
        double previous = 0;
        for (int i = 0; i < count; i++) {
            int id = scene[records + 4 * i];
            if (id < 0 || id >= scene[4]) throw new IllegalArgumentException("Bad PBE1 triangle");
            double cdf = i + 1 == count ? 1 : Float.intBitsToFloat(scene[records + 4 * i + 1]);
            if (!(cdf >= previous && cdf <= 1)) return new int[0];
            weights[i] = cdf - previous;
            previous = cdf;
            // Use a captured vertex, not a rounded centroid. The shader must
            // classify the same emitter identically on a BSDF hit.
            for (int axis = 0; axis < 3; axis++) {
                float value = Float.intBitsToFloat(scene[triangles + 16 * id + axis]);
                if (!Float.isFinite(value) || Math.abs(value) > 1.e8f) return new int[0];
                int cell = (int) Math.floor(value * SCALE);
                cells[3 * i + axis] = cell;
                low[axis] = Math.min(low[axis], cell - 1);
                high[axis] = Math.max(high[axis], cell + 1);
            }
        }
        int[] size = new int[3];
        int volume = 1;
        for (int axis = 0; axis < 3; axis++) {
            size[axis] = high[axis] - low[axis] + 1;
            if (size[axis] > MAX_CELLS / volume) return new int[0];
            volume *= size[axis];
        }

        int first = HEADER + ROW_WORDS * (volume + 2); // global row, local rows and sentinel
        int words = first + ENTRY_WORDS * 28 * count;
        if (words > availableWords) return new int[0];
        int[] grid = new int[words];
        grid[0] = Float.floatToIntBits(SCALE);
        System.arraycopy(low, 0, grid, 1, 3);
        System.arraycopy(size, 0, grid, 4, 3);
        grid[HEADER] = first;
        for (int i = 0; i < count; i++) grid[first + ENTRY_WORDS * i] = i;

        int[] cursor = new int[volume];
        distribute(null, cursor, cells, low, size);
        int next = first + ENTRY_WORDS * count;
        for (int i = 0; i < volume; i++) {
            int n = cursor[i];
            grid[HEADER + ROW_WORDS * (i + 1)] = cursor[i] = next;
            next += ENTRY_WORDS * n;
        }
        grid[HEADER + ROW_WORDS * (volume + 1)] = next;
        distribute(grid, cursor, cells, low, size);

        double[] probabilities = new double[count];
        int[] stack = new int[count];
        for (int i = 0; i <= volume; i++)
            buildAliasRow(grid, HEADER + ROW_WORDS * i, weights, probabilities, stack);
        return grid;
    }

    // First count the entries, then fill each row without allocating a list per cell.
    private static void distribute(int[] grid, int[] cursor, int[] cells, int[] low, int[] size) {
        for (int i = 0; i < cells.length / 3; i++) {
            int x = cells[3*i] - low[0], y = cells[3*i+1] - low[1], z = cells[3*i+2] - low[2];
            for (int dz = -1; dz <= 1; dz++) {
                for (int dy = -1; dy <= 1; dy++) {
                    int row = x + size[0] * (y + dy + size[1] * (z + dz));
                    for (int cell = row - 1; cell <= row + 1; cell++) {
                        if (grid == null) cursor[cell]++;
                        else {
                            grid[cursor[cell]] = i;
                            cursor[cell] += ENTRY_WORDS;
                        }
                    }
                }
            }
        }
    }

    private static void buildAliasRow(int[] grid, int row, double[] weights, double[] q, int[] stack) {
        int start = grid[row], end = grid[row + ROW_WORDS];
        double total = 0;
        for (int j = start; j < end; j += ENTRY_WORDS) total += weights[grid[j]];
        if (total <= 0) return;
        grid[row + 1] = Float.floatToIntBits((float) (1 / total));
        // Walker alias sampling. Small and large columns occupy opposite ends
        // of the scratch array. Fill each small column with part of a large one.
        int n = (end - start) / ENTRY_WORDS;
        int small = 0, large = n;
        for (int j = 0; j < n; j++) {
            q[j] = n * weights[grid[start + ENTRY_WORDS * j]] / total;
            if (q[j] < 1) stack[small++] = j;
            else stack[--large] = j;
        }
        while (small > 0 && large < n) {
            int a = stack[--small], b = stack[large++];
            int slot = start + ENTRY_WORDS * a;
            grid[slot] |= grid[start + ENTRY_WORDS * b] << 16;
            grid[slot + 1] = Float.floatToIntBits((float) q[a]);
            q[b] -= 1 - q[a];
            if (q[b] < 1) stack[small++] = b;
            else stack[--large] = b;
        }
        for (int j = 0; j < small; j++) grid[start + ENTRY_WORDS * stack[j] + 1] = Float.floatToIntBits(1);
        for (int j = large; j < n; j++) grid[start + ENTRY_WORDS * stack[j] + 1] = Float.floatToIntBits(1);
    }
}
