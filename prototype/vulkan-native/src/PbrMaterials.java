package prism.primary;

import java.awt.Rectangle;
import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.HashMap;
import java.util.HexFormat;
import java.util.Map;
import java.util.zip.ZipFile;
import javax.imageio.ImageIO;
import javax.imageio.stream.MemoryCacheImageInputStream;

/** Binds local PBR sheets to MTL1 frames without changing capture IDs or raw material bytes. */
final class PbrMaterials {
    record Binding(int levelTable, double roughness, double scatterRadius, double scatterWeight) {}
    private record Profile(String path, int width, int height, double roughness, double radius, double weight) {}
    private record Frame(int pixels, int width, int height, boolean cutout) {}

    private static final String HEADER = "sprite\tframeWidth\tframeHeight\tframeSha256\tprofile\troughness"
        + "\tmetallic\tior\tscatterRadius\tscatterWeight\tlayers\temission\tbinding";
    private final ZipFile archive;
    private final Map<String, Profile> profiles = new HashMap<>();
    private final Map<Frame, Binding> frames = new HashMap<>();
    private final MessageDigest sha256;

    static ZipFile open(Path directory) throws IOException {
        String configured = System.getProperty("prism.pbr");
        Path file = configured == null ? directory.resolve("materials.pbr.zip") : Path.of(configured);
        if (configured == null && Files.notExists(file)) return null;
        return new ZipFile(file.toFile());
    }

    PbrMaterials(ZipFile archive) throws IOException {
        this.archive = archive;
        try {
            sha256 = MessageDigest.getInstance("SHA-256");
        } catch (NoSuchAlgorithmException impossible) {
            throw new AssertionError(impossible);
        }
        var index = archive.getEntry("materials.tsv");
        if (index == null) throw new IOException("PBR archive is missing materials.tsv");
        try (var reader = new BufferedReader(new InputStreamReader(archive.getInputStream(index), StandardCharsets.UTF_8))) {
            // Authoring statistics may follow the binding column.
            String header = reader.readLine();
            if (header == null || !(header.equals(HEADER) || header.startsWith(HEADER + "\t")))
                throw new IOException("Unsupported PBR material table");
            for (String line; (line = reader.readLine()) != null;) {
                String[] row = line.split("\t", -1);
                if (row.length < 13) throw new IOException("Malformed PBR material row");
                if (row[12].equals("alias") || row[12].equals("ambiguous")) continue;
                if (!row[12].equals("native") || !row[0].startsWith("minecraft:") || row[3].length() != 64)
                    throw new IOException("Invalid PBR binding for " + row[0]);
                var profile = new Profile(row[0].substring("minecraft:".length()), Integer.parseInt(row[1]),
                    Integer.parseInt(row[2]), value(row[5], 1), value(row[8], 64), value(row[9], 1));
                if (profiles.putIfAbsent(row[3], profile) != null)
                    throw new IOException("Duplicate PBR frame for " + row[0]);
            }
        }
    }

    private static double value(String field, double max) throws IOException {
        double result = Double.parseDouble(field);
        if (!Double.isFinite(result) || result < 0 || result > max)
            throw new IOException("Invalid PBR material parameter " + field);
        return result;
    }

    private void updateWord(int rgba) {
        for (int shift = 0; shift < 32; shift += 8) sha256.update((byte)(rgba >>> shift));
    }

    Binding bind(TransportTables table, int[] scene, int pixels, int width, int height, boolean cutout)
            throws IOException {
        // MTL1 shares frames across block states and biome tints. Cache misses
        // as well, but keep different cutout policies in separate mip chains.
        var frame = new Frame(pixels, width, height, cutout);
        if (frames.containsKey(frame)) return frames.get(frame);
        updateWord(width);
        updateWord(height);
        for (int i = 0; i < width * height; i++) {
            int rgba = scene[pixels+i];
            updateWord((rgba >>> 24) == 0 ? 0 : rgba);
        }
        var profile = profiles.get(HexFormat.of().formatHex(sha256.digest()));
        Binding binding = null;
        if (profile != null) {
            if (profile.width != width || profile.height != height)
                throw new IOException("PBR frame dimensions disagree with MTL1 for " + profile.path);
            var maps = new Maps(readFrame("normal", profile), readFrame("surface", profile), readFrame("f0", profile));
            int levelTable = maps.append(table, frame, scene);
            binding = new Binding(levelTable, profile.roughness, profile.radius, profile.weight);
        }
        frames.put(frame, binding);
        return binding;
    }

    private int[] readFrame(String channel, Profile profile) throws IOException {
        String name = channel + "/" + profile.path + ".png";
        var entry = archive.getEntry(name);
        if (entry == null) throw new IOException("Missing PBR map " + name);
        int w = profile.width, h = profile.height;
        var reader = ImageIO.getImageReadersByFormatName("png").next();
        try (var input = archive.getInputStream(entry); var image = new MemoryCacheImageInputStream(input)) {
            reader.setInput(image, true, true);
            if (reader.getWidth(0) % w != 0 || reader.getHeight(0) % h != 0)
                throw new IOException("PBR sheet does not match frame size for " + name);
            var params = reader.getDefaultReadParam();
            params.setSourceRegion(new Rectangle(0, 0, w, h));
            return reader.read(0, params).getRGB(0, 0, w, h, null, 0, w);
        } finally {
            reader.dispose();
        }
    }

    private record Maps(int[] normal, int[] surface, int[] f0) {
        int append(TransportTables table, Frame frame, int[] scene) {
            int levels = TransportSettings.MIPMAPS ? TransportTables.mipLevels(frame.width, frame.height) : 0;
            int offsets = table.reserve(1 + levels);
            for (int level = 0; level <= levels; level++) {
                int step = 1 << level;
                int width = Math.ceilDiv(frame.width, step), height = Math.ceilDiv(frame.height, step);
                int address = table.reserve(Math.multiplyExact(2, Math.multiplyExact(width, height)));
                table.put(offsets + level, address);
                for (int y = 0; y < frame.height; y += step) {
                    for (int x = 0; x < frame.width; x += step) {
                        filter(table, address, frame, scene, x, y, step);
                        address += 2;
                    }
                }
            }
            return offsets;
        }

        // Integrate the original footprint so odd edge cells keep their actual
        // area. Unresolved normal variation broadens the GGX slope distribution.
        private void filter(TransportTables table, int address, Frame frame, int[] scene, int x, int y, int step) {
            int right = Math.min(frame.width, x + step), bottom = Math.min(frame.height, y + step);
            double weight = 0, nx = 0, ny = 0, spread = 0, metal = 0, red = 0, green = 0, blue = 0;
            for (int v = y; v < bottom; v++) for (int u = x; u < right; u++) {
                int i = v*frame.width + u;
                double a = frame.cutout ? (scene[frame.pixels+i] >>> 24) / 255. : 1;
                double dx = ((normal[i] >> 16 & 255) - 128) / 127.;
                double dy = ((normal[i] >> 8 & 255) - 128) / 127.;
                double r = (surface[i] >> 16 & 255) / 255.;
                weight += a;
                nx += a * dx;
                ny += a * dy;
                spread += a * (r*r*r*r + dx*dx + dy*dy);
                metal += a * (surface[i] >> 8 & 255);
                red += a * (f0[i] >> 16 & 255);
                green += a * (f0[i] >> 8 & 255);
                blue += a * (f0[i] & 255);
            }
            if (weight == 0) return;
            nx /= weight;
            ny /= weight;
            double roughness = Math.sqrt(Math.sqrt(Math.clamp(spread / weight - nx*nx - ny*ny, 0., 1.)));
            double coverage = weight / ((right-x)*(bottom-y));
            table.put(address, pack(128 + 127*nx, 128 + 127*ny, 255*roughness, metal/weight));
            table.put(address+1, pack(red/weight, green/weight, blue/weight, 255*coverage));
        }

        private static int pack(double x, double y, double z, double w) {
            return (int)Math.round(x) | (int)Math.round(y) << 8 | (int)Math.round(z) << 16 | (int)Math.round(w) << 24;
        }
    }
}
