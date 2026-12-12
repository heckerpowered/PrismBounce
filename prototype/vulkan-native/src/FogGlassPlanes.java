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
        var representatives = new ArrayList<Integer>();
        var byPlane = new HashMap<Plane, Integer>();
        int[] planeIds = null;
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
            var id = byPlane.get(plane);
            if (id == null) {
                representatives.add(i);
                id = representatives.size(); // zero identifies the direct connection
                byPlane.put(plane, id);
            }
            planeIds[i] = id;
        }
        int words = Math.addExact(1 + representatives.size(), planeIds == null ? 0 : triangles);
        int[] out = Arrays.copyOf(scene, Math.addExact(scene.length, words));
        int at = scene.length;
        out[at++] = representatives.size();
        for (int triangle : representatives) out[at++] = triangle;
        if (planeIds != null) System.arraycopy(planeIds, 0, out, at, triangles);
        return out;
    }

    private static Plane plane(int[] scene, int at, int mediumKey) {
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
        return new Plane(mediumKey, nx + 0., ny + 0., nz + 0., (nx*x + ny*y + nz*z) + 0.);
    }
}
