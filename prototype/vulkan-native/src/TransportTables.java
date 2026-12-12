package prism.primary;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Arrays;
import java.util.Properties;

/** Scene-local sampling data. All offsets are absolute uint indices into binding 1. */
final class TransportTables {
    private final int base;
    private int[] words = new int[4096];
    private int length;
    private final Properties settings;

    private TransportTables(int base, Properties settings) {
        this.base = base;
        this.settings = settings;
    }

    int reserve(int count) {
        int at = length;
        length = Math.addExact(length, count);
        if (length > words.length) words = Arrays.copyOf(words, Math.max(length, words.length + words.length / 2));
        return Math.addExact(base, at);
    }
    void put(int address, int value) { words[address - base] = value; }
    void putFloat(int address, double value) { put(address, Float.floatToIntBits((float)value)); }

    static int[] append(int[] scene, Path directory, double originY, int farTable) throws IOException {
        var settings = new Properties();
        var file = directory.resolve("transport.properties");
        if (Files.isRegularFile(file)) {
            try (var reader = Files.newBufferedReader(file)) { settings.load(reader); }
        }
        var table = new TransportTables(scene.length, settings);
        int header = table.reserve(TransportSettings.VOLUME_WALK ? 16 : 10);
        if (TransportSettings.VOLUME_WALK) table.captureBounds(header+10, scene, farTable);
        table.put(header, table.materials(scene,header));
        table.putFloat(header+5, table.number("seaLevel", 63, -4096, 4096) - originY);
        table.putFloat(header+6, table.number("apertureRadius", 0, 0, 2));
        table.putFloat(header+7, table.number("focusDistance", 8, .01, 1000000));
        if (TransportSettings.ATMOSPHERE || TransportSettings.SKY)
            table.put(header+1, AtmosphereTables.append(table, TransportSettings.ATMOSPHERE));
        if (TransportSettings.SKY) table.portals(header);
        if (TransportSettings.PATH_MEDIA)
            table.put(header+9, TransportMedia.append(table, scene, directory, settings));
        if (TransportSettings.SPECTRAL)
            table.put(header+4, SpectralTables.append(table, directory.resolve("srgb.coeff")));
        var result = Arrays.copyOf(scene, Math.addExact(scene.length, table.length));
        System.arraycopy(table.words, 0, result, scene.length, table.length);
        System.out.printf("PRISM_TRANSPORT profile=%s extraMiB=%.2f portals=%d features=%s%n",
            TransportSettings.PROFILE,table.length/262144.,result[header+3],
            TransportSettings.definitions().replace("#define PRISM_", "").replace("\n", " ").trim());
        return result;
    }

    // The outermost PFT1 tile encloses all finer levels. Its Y base is
    // world zero, with 384 layers from -64 through 319. Keep the PBM1
    // bounds too, since a single far tile need not enclose the native mesh.
    private void captureBounds(int address, int[] scene, int farTable) {
        int tile = farTable == 0 ? 0 : scene[farTable + scene[farTable]];
        float span = tile == 0 ? 0 : (float)scene[tile+3] * scene[tile+4];
        for (int axis = 0; axis < 3; axis++) {
            float low = 0, high = 0;
            if (scene[3] > 0) {
                low = Float.intBitsToFloat(scene[6+axis]);
                high = Float.intBitsToFloat(scene[9+axis]);
            }
            if (tile != 0) {
                float base = Float.intBitsToFloat(scene[tile+axis]);
                float start = axis == 1 ? base-64 : base;
                float end = base + (axis == 1 ? 320 : span);
                low = scene[3] > 0 ? Math.min(low, start) : start;
                high = scene[3] > 0 ? Math.max(high, end) : end;
            }
            putFloat(address+axis, low);
            putFloat(address+3+axis, high);
        }
    }

    static boolean hasSubsurface(int[] captured) {
        int header = captured[captured.length-5];
        return captured[header+8] != 0;
    }

    double number(String name, double defaultValue, double min, double max) {
        double value = Double.parseDouble(settings.getProperty(name, Double.toString(defaultValue)));
        if (!Double.isFinite(value) || value < min || value > max) throw new IllegalArgumentException(name);
        return value;
    }


    private void portals(int header) {
        int count = Integer.parseInt(settings.getProperty("portals", "0"));
        if (count < 0 || count > 64) throw new IllegalArgumentException("portals must be 0..64");
        int start = reserve(count * 9);
        put(header+2, start);
        put(header+3, count);
        for (int i = 0; i < count; i++) {
            String name = "portal." + i;
            String[] values = settings.getProperty(name, "").trim().split("[,\\s]+");
            if (values.length != 9) throw new IllegalArgumentException(name + " needs corner and two edge vectors");
            float[] a = new float[9];
            for (int k = 0; k < a.length; k++) {
                a[k] = Float.parseFloat(values[k]);
                if (!Float.isFinite(a[k])) throw new IllegalArgumentException(name);
                putFloat(start + 9*i + k, a[k]);
            }
            var u = new org.joml.Vector3f(a[3], a[4], a[5]);
            var v = new org.joml.Vector3f(a[6], a[7], a[8]);
            if (!(u.cross(v).lengthSquared() > 1.e-10f)) throw new IllegalArgumentException("Degenerate " + name);
        }
    }

    private int materials(int[] scene, int header) {
        int mtl = 2 + scene[0];
        int count = scene[mtl+1];
        int records = reserve(Math.multiplyExact(5, count));
        boolean[] scattering = new boolean[count];
        boolean hasScattering = false;
        double roughness = number("roughness", .6, 0, 1);
        for (int i = 0; i < count; i++) {
            int at = mtl + 4 + i*8, entry = records + i*5;
            String key = "material." + i + ".";
            putFloat(entry+2, number(key+"roughness", roughness, 0, 1));
            double radius = number(key+"scatterRadius", 0, 0, 64);
            double weight = number(key+"scatterWeight", .5, 0, 1);
            scattering[i] = TransportSettings.SSS && radius > 0 && weight > 0;
            hasScattering |= scattering[i];
            putFloat(entry+3, scattering[i] ? radius : 0);
            putFloat(entry+4, weight);
            int width = scene[at], height = scene[at+1];
            int offset = scene[at+2];
            if (width <= 0 || height <= 0 || offset < 0 || offset + (long)width*height > scene[mtl+3])
                throw new IllegalArgumentException("Invalid MTL1 texel range for material " + i);
            if (!TransportSettings.MIPMAPS) continue;
            int pixels = mtl + scene[mtl+2] + offset;
            mipChain(entry, width, height, scene, pixels, scene[at+3] == 1);
        }
        if (hasScattering) put(header+8, SubsurfaceGroups.append(this, scene, scattering));
        return records;
    }

    // Each level has its own dimensions. Downsample in linear light and do not
    // bleed invisible sprite borders into cutouts, even for non-power-of-two sprites.
    private void mipChain(int entry, int w, int h, int[] scene, int pixels, boolean cutout) {
        int baseWidth = w, baseHeight = h;
        int levels = 32 - Integer.numberOfLeadingZeros(Math.max(w,h)-1);
        if (levels == 0) return;
        int descriptors = reserve(3*levels);
        put(entry, descriptors);
        put(entry+1, levels);
        double[] texels = new double[Math.multiplyExact(4, Math.multiplyExact(w,h))];
        for (int i = 0; i < w*h; i++) {
            int rgba = scene[pixels+i];
            double a = cutout ? (rgba >>> 24)/255.0 : 1;
            texels[4*i+3] = a;
            for (int c = 0; c < 3; c++) {
                double x = ((rgba >>> (8*c)) & 255)/255.0;
                texels[4*i+c] = a * (x <= .04045 ? x / 12.92 : Math.pow((x+.055)/1.055, 2.4));
            }
        }
        for (int level = 0; level < levels; level++) {
            int nextW = (w+1)/2, nextH = (h+1)/2;
            int data = reserve(nextW*nextH);
            boolean coverage = cutout && (TransportSettings.COVERAGE_MIPS || TransportSettings.BILINEAR);
            int alpha = coverage ? reserve(Math.ceilDiv(nextW*nextH, 4)) : 0;
            long step = 1L << (level+1);
            put(descriptors+3*level, data);
            put(descriptors+3*level+1, nextW);
            put(descriptors+3*level+2, nextH);
            for (int y = 0; y < nextH; y++) for (int x = 0; x < nextW; x++) {
                int dst = y*nextW+x;
                for (int c = 0; c < 4; c++) {
                    double sum = 0;
                    for (int j = 2*y; j < Math.min(2*y+2,h); j++)
                        for (int k = 2*x; k < Math.min(2*x+2,w); k++) sum += texels[4*(w*j+k)+c];
                    texels[4*dst+c] = sum;
                }
                double scale = 1023 / Math.max(1.e-12, texels[4*dst+3]);
                int rgb = 0;
                for (int c = 0; c < 3; c++) rgb |= (int)Math.round(texels[4*dst+c]*scale) << (c*10);
                put(data+dst, rgb);
                if (coverage) {
                    // The sums retain original texel counts, including the
                    // smaller last block of an odd-sized sprite.
                    long cells = Math.min(step, baseWidth-x*step) * Math.min(step, baseHeight-y*step);
                    int value = (int)Math.round(255*texels[4*dst+3]/cells);
                    words[alpha-base+dst/4] |= value << (8*(dst&3));
                }
            }
            w = nextW;
            h = nextH;
        }
    }
}
