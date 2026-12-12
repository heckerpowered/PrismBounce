package prism.primary;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.file.Files;
import java.nio.file.NoSuchFileException;
import java.nio.file.Path;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;

/** Index captured optical interfaces by oriented support plane for manifold light sampling. */
final class FogGlassPlanes {
    private record Plane(int mediumKey, double nx, double ny, double nz, double offset) {}

    private record TrianglePlane(Plane key, double area) {}
    private static final class Support {
        final int id, triangle;
        double area;

        Support(int id, int triangle) {
            this.id = id;
            this.triangle = triangle;
        }
    }

    /** Read optional optical measurements after the hardware layout has checked the original MTL1. */
    static void applyOpticalSidecar(Path scene, byte[] materials) throws IOException {
        byte[] data;
        try {
            data = Files.readAllBytes(scene.resolve("fog-optics.bin"));
        } catch (NoSuchFileException absent) {
            return;
        }
        var source = ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN);
        var target = ByteBuffer.wrap(materials).order(ByteOrder.LITTLE_ENDIAN);
        if (materials.length < 16 || data.length < 40 || source.getInt() != 0x314f4746)
            throw new IOException("Invalid FGO1 material optics");
        int count = source.getInt();
        if (count < 0 || count != target.getInt(4) || data.length != 40L+4L*count || materials.length < 16L+32L*count)
            throw new IOException("FGO1 material count differs from MTL1");
        byte[] expected = new byte[32];
        source.get(expected);
        try {
            if (!MessageDigest.isEqual(expected, MessageDigest.getInstance("SHA-256").digest(materials)))
                throw new IOException("fog-optics.bin belongs to different materials.mtl bytes");
        } catch (NoSuchAlgorithmException impossible) {
            throw new AssertionError(impossible);
        }
        for (int i=0; i<count; i++) target.putInt(16+32*i+28, source.getInt());
    }

    static int[] append(int[] scene) {
        int materialBase = 2 + scene[0];
        int triangles = scene[4];
        int triangleBase = 6 + 10 * scene[3];
        var supports = new ArrayList<Support>();
        var byPlane = new HashMap<Plane, Support>();
        int[] planeIds = null;
        var bounds = new float[]{Float.POSITIVE_INFINITY, Float.POSITIVE_INFINITY, Float.POSITIVE_INFINITY,
                                 Float.NEGATIVE_INFINITY, Float.NEGATIVE_INFINITY, Float.NEGATIVE_INFINITY};
        for (int i = 0; i < triangles; i++) {
            int at = triangleBase + 16 * i;
            int material = scene[at + 15];
            if (material < 0 || material >= scene[materialBase + 1])
                throw new IllegalArgumentException("Triangle references an unknown MTL1 material");
            int optics = scene[materialBase + 4 + 8 * material + 7];
            if (optics == 0) continue;
            if ((optics >>> 24) == 0) throw new IllegalArgumentException("Invalid MTL1 glass IOR");
            // The support's representative also identifies its volume. Two
            // coplanar materials can share IOR and tint but scatter differently.
            var plane = plane(scene, at, TransportSettings.PATH_MEDIA ? material : optics);
            if (plane == null) continue;
            if (planeIds == null) planeIds = new int[triangles];
            var support = byPlane.get(plane.key());
            if (support == null) {
                support = new Support(supports.size() + 1, i); // zero identifies a direct connection
                supports.add(support);
                byPlane.put(plane.key(), support);
            }
            planeIds[i] = support.id;
            if (TransportSettings.REALTIME) {
                for (int k = 0; k < 9; k++) {
                    int axis = k % 3;
                    float value = Float.intBitsToFloat(scene[at + k]);
                    bounds[axis] = Math.min(bounds[axis], value);
                    bounds[axis + 3] = Math.max(bounds[axis + 3], value);
                }
                support.area += plane.area();
            }
        }
        int words = Math.addExact(1 + supports.size(), planeIds == null ? 0 : triangles);
        if (TransportSettings.REALTIME && !supports.isEmpty()) words = Math.addExact(words, 7 + supports.size());
        int[] out = Arrays.copyOf(scene, Math.addExact(scene.length, words));
        int at = scene.length;
        out[at++] = supports.size();
        for (var support : supports) out[at++] = support.triangle;
        if (planeIds != null) System.arraycopy(planeIds, 0, out, at, triangles);
        if (TransportSettings.REALTIME && !supports.isEmpty()) {
            // Only the realtime shader consumes the six bounds and the N+1
            // normalized CDF entries after the existing triangle-to-plane map.
            at += triangles;
            for (float value : bounds) out[at++] = Float.floatToRawIntBits(value);
            double total = 0;
            for (var support : supports) total += support.area;
            double sum = 0;
            out[at++] = 0;
            for (int i = 0; i < supports.size(); i++) {
                sum += supports.get(i).area;
                double probability = .75 * sum / total + .25 * (i + 1) / supports.size();
                out[at++] = Float.floatToRawIntBits((float)probability);
            }
        }
        return out;
    }

    private static TrianglePlane plane(int[] scene, int at, int mediumKey) {
        double x = Float.intBitsToFloat(scene[at]);
        double y = Float.intBitsToFloat(scene[at + 1]);
        double z = Float.intBitsToFloat(scene[at + 2]);
        double ux = Float.intBitsToFloat(scene[at + 3]) - x;
        double uy = Float.intBitsToFloat(scene[at + 4]) - y;
        double uz = Float.intBitsToFloat(scene[at + 5]) - z;
        double vx = Float.intBitsToFloat(scene[at + 6]) - x;
        double vy = Float.intBitsToFloat(scene[at + 7]) - y;
        double vz = Float.intBitsToFloat(scene[at + 8]) - z;
        double nx = uy * vz - uz * vy, ny = uz * vx - ux * vz, nz = ux * vy - uy * vx;
        double length = Math.sqrt(nx * nx + ny * ny + nz * nz);
        if (!(length > 0) || !Double.isFinite(length)) return null;
        nx /= length;
        ny /= length;
        nz /= length;
        // Canonicalize signed zero. Distinct keys remain disjoint through triangle IDs,
        // including when rounding splits a nearly coplanar pair into separate supports.
        var key = new Plane(mediumKey, nx + 0., ny + 0., nz + 0., (nx*x + ny*y + nz*z) + 0.);
        return new TrianglePlane(key, .5 * length);
    }
}
