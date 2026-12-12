package prism.primary;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.HashMap;
import java.util.Properties;

/** Scene-local optical volumes, independent of the surface shading records. */
final class TransportMedia {
    private static final int WORDS = 6;

    // A closed region can use different sprites on its top and sides.
    private record Medium(int optics, int priority, float scattering, float anisotropy,
                          float dispersion, int density) {}
    private record Grid(Path path, int width, int height, int depth, float x, float y, float z, float cellSize) {}

    static int append(TransportTables table, int[] scene, Path directory, Properties settings) throws IOException {
        int mtl = 2 + scene[0], count = scene[mtl+1];
        int records = 0;
        var regions = new HashMap<Medium, Integer>();
        var grids = new HashMap<Grid, Integer>();
        for (int id = 0; id < count; id++) {
            int optics = scene[mtl+4+8*id+7];
            if (optics == 0) continue;
            if (records == 0) records = table.reserve(Math.addExact(1, Math.multiplyExact(WORDS, count)));
            String key = "medium." + id + ".";
            int priority = Integer.parseInt(settings.getProperty(key+"priority", "0"));
            float scattering = (float)table.number(key+"scattering", 0, 0, 10000);
            float anisotropy = (float)table.number(key+"anisotropy", 0, -.99, .99);
            double abbe = table.number(key+"abbeNumber", 0, 0, 10000);
            if (abbe > 0 && abbe < 1) throw new IllegalArgumentException(key+"abbeNumber must be zero or at least 1");
            float dispersion = cauchyCoefficient(optics, abbe);
            int density = 0;
            if (settings.containsKey(key+"densityFile")) {
                Grid grid = grid(directory, table, settings, key);
                Integer address = grids.get(grid);
                if (address == null) {
                    address = appendGrid(table, grid);
                    grids.put(grid, address);
                }
                density = address;
            }
            var medium = new Medium(optics, priority, scattering, anisotropy, dispersion, density);
            regions.putIfAbsent(medium, id+1); // zero is outside air
            int entry = records+1+WORDS*id;
            table.put(entry, regions.get(medium));
            table.put(entry+1, priority);
            table.putFloat(entry+2, scattering);
            table.putFloat(entry+3, anisotropy);
            table.putFloat(entry+4, dispersion);
            table.put(entry+5, density);
        }
        if (records != 0) table.put(records, grids.size());
        return records;
    }

    // Region IDs are one-based canonical material numbers. The current
    // medium stays unpacked. Three more words hold the inactive layers.
    static int layerBits(int[] scene) {
        int materialCount = scene[3 + scene[0]];
        return Math.max(4, Integer.SIZE - Integer.numberOfLeadingZeros(materialCount));
    }

    static boolean hasDensity(int[] scene) {
        int records = scene[scene[scene.length-5]+9];
        return records != 0 && scene[records] != 0;
    }

    // n(lambda) = nd + B (1/lambda² - 1/d²), wavelengths in micrometers.
    // Vd = (nd - 1)/(nF - nC) fixes the remaining coefficient.
    private static float cauchyCoefficient(int optics, double abbe) {
        if (abbe == 0) return 0;
        double f = .48613, c = .65627;
        return (float)((optics >>> 24)*.01 / (abbe * (1/(f*f) - 1/(c*c))));
    }

    private static String[] triple(Properties settings, String key) {
        String[] values = settings.getProperty(key, "").trim().split("[,\\s]+");
        if (values.length != 3) throw new IllegalArgumentException(key + " needs three coordinates");
        return values;
    }

    private static Grid grid(Path directory, TransportTables table, Properties settings, String key) {
        String[] size = triple(settings, key+"densitySize");
        String[] origin = triple(settings, key+"densityOrigin");
        int width = Integer.parseInt(size[0]), height = Integer.parseInt(size[1]), depth = Integer.parseInt(size[2]);
        if (width <= 0 || height <= 0 || depth <= 0) throw new IllegalArgumentException(key+"densitySize");
        float x = Float.parseFloat(origin[0]), y = Float.parseFloat(origin[1]), z = Float.parseFloat(origin[2]);
        if (!Float.isFinite(x) || !Float.isFinite(y) || !Float.isFinite(z))
            throw new IllegalArgumentException(key+"densityOrigin");
        float step = (float)table.number(key+"densityCellSize", 1, .00001, 100000);
        Path path = directory.resolve(settings.getProperty(key+"densityFile")).normalize();
        return new Grid(path, width, height, depth, x, y, z, step);
    }

    // X advances fastest. Four normalized densities share a uint. A field
    // reused by different optical volumes occupies one copy in the scene.
    private static int appendGrid(TransportTables table, Grid grid) throws IOException {
        int count = Math.multiplyExact(Math.multiplyExact(grid.width, grid.height), grid.depth);
        if (Files.size(grid.path) != count) throw new IOException(grid.path+" must contain "+count+" density bytes");
        int address = table.reserve(7+Math.ceilDiv(count, 4));
        table.put(address, grid.width);
        table.put(address+1, grid.height);
        table.put(address+2, grid.depth);
        table.putFloat(address+3, grid.x);
        table.putFloat(address+4, grid.y);
        table.putFloat(address+5, grid.z);
        table.putFloat(address+6, grid.cellSize);
        try (var input = new java.io.BufferedInputStream(Files.newInputStream(grid.path))) {
            int packed = 0;
            for (int i = 0; i < count; i++) {
                int value = input.read();
                if (value < 0) throw new IOException("Incomplete density field " + grid.path);
                packed |= value << (8*(i&3));
                if ((i&3) == 3 || i+1 == count) {
                    table.put(address+7+i/4, packed);
                    packed = 0;
                }
            }
        }
        return address;
    }
}
