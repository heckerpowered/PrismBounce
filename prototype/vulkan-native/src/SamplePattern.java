package prism.primary;

import java.util.Arrays;

final class SamplePattern {
    // Both shader and RR use the same quantized pixel offset, with no matrix jitter in motion.
    static int jitter(int frame) {
        int x = Integer.reverse(frame) >>> 16;
        double y = 0;
        for (double place = 1.0/3; frame > 0; frame /= 3, place /= 3) y += (frame % 3)*place;
        return x | ((int)(y*65536) << 16);
    }

    static float offset(int component) { return ((component & 65535)+.5f)/65536f - .5f; }

    // Progressive toroidal ranks. Repel samples in the same 2D slice and along
    // the same pixel's time axis, without coupling unrelated pixels across frames.
    static int[] appendRanks(int[] scene) {
        int side = 16, pixels = side*side, count = pixels*side;
        int[] result = Arrays.copyOf(scene, scene.length + count);
        double[] energy = new double[count];
        double[] kernel = new double[side];
        for (int i = 0; i < side; i++) {
            int d = Math.min(i, side-i);
            kernel[i] = Math.exp(-d*d/3.0);
        }
        for (int rank = 0; rank < count; rank++) {
            int best = 0;
            for (int i = 1; i < count; i++) if (energy[i] < energy[best]) best = i;
            result[scene.length+best] = rank;
            energy[best] = Double.POSITIVE_INFINITY;
            int slice = best/pixels, pixel = best%pixels;
            for (int p = 0; p < pixels; p++) {
                int dx = Math.abs(p%side - pixel%side), dy = Math.abs(p/side - pixel/side);
                energy[slice*pixels+p] += kernel[dx]*kernel[dy];
            }
            for (int t = 0; t < side; t++) energy[t*pixels+pixel] += kernel[Math.abs(t-slice)];
        }
        return result;
    }
}
