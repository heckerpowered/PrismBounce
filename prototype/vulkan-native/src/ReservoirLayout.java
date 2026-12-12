package prism.primary;

/** Binding 11 has two banks of 16-byte records owned by one renderer. */
record ReservoirLayout(Mode mode, int tileSize, long bytes, String definitions) {
    ReservoirLayout(Mode mode, int tileSize, long bytes) { this(mode, tileSize, bytes, ""); }

    enum Mode { DI, SCENE, INDEPENDENT, GUIDED, FOG, COMBINED }

    static final int SPATIAL_RECORDS = 6;
    boolean combined() { return mode == Mode.COMBINED; }
    boolean guided() { return mode == Mode.GUIDED; }

    private static long historyBudget(long maxBytes) {
        int budgetMiB = Integer.getInteger("prism.historyMiB", 272);
        if (budgetMiB <= 0) throw new IllegalArgumentException("historyMiB must be positive");
        return Math.min(maxBytes, budgetMiB * 1048576L);
    }

    // Standalone linear accumulation follows the two proposal banks and
    // precedes the optional camera medium record. Budget the banks first.
    long accumulationBytes(int width, int height, long availableBytes) {
        long required = 16L * width * height;
        return required <= historyBudget(availableBytes) - bytes ? required : 0;
    }

    // Only the surface key is unconditional. Allocate contiguous records
    // and emit their shader offsets from the very same plan used for sizing.
    private static final class TileRecords {
        private final StringBuilder defines = new StringBuilder();
        private int count = 1;

        TileRecords(boolean emitters, boolean glass, boolean scattering) {
            reserve("DI", "DI_SLOT", 2, TransportSettings.DI && emitters);
            reserve("PT", "PT_SLOT", 1, TransportSettings.PT);
            reserve("GI", "GI_SLOT", 4, TransportSettings.GI);
            reserve("CONDITIONAL", "SUFFIX_SLOT", 1, TransportSettings.option("conditional", true));
            reserve("GRADIENT", "GRADIENT_SLOT", 1, TransportSettings.option("temporalGradient", true));
            reserve("VOLUME", "FOG_SLOT", 2, TransportSettings.option("volumeReuse", true));
            reserve("AREA", "AREA_SLOT", 1, TransportSettings.AREA);
            reserve("SSS", "SSS_SLOT", 1, scattering);
            reserve("SMS", "SMS_SLOT", 1, glass && TransportSettings.option("sms", true));
            defines.append("#define HISTORY_STRIDE ").append(count).append('\n');
        }

        private void reserve(String feature, String slot, int records, boolean enabled) {
            if (!enabled) return;
            TransportSettings.define(defines, "PRISM_" + feature, true);
            defines.append("#define ").append(slot).append(' ').append(count).append('\n');
            count += records;
        }
    }

    static ReservoirLayout choose(int width, int height, long maxBytes, int[] scene) {
        int emission = 2 + scene[0] + scene[1];
        boolean hasEmitters = scene[emission + 3] > 0;
        String oldFogSwitch = System.getProperty("prism.fog.resampling");
        String requested = System.getProperty("prism.restir", oldFogSwitch != null ? "fog" : TransportSettings.UNIFIED ? "combined" : "di");
        if (TransportSettings.VOLUME_WALK) requested = "independent";
        Mode mode = switch (requested) {
            case "combined" -> Mode.COMBINED;
            case "di" -> Mode.DI;
            case "scene" -> Mode.SCENE;
            case "independent" -> Mode.INDEPENDENT;
            case "fog" -> Mode.FOG;
            default -> throw new IllegalArgumentException("prism.restir must be combined, di, scene, independent or fog");
        };
        if (TransportSettings.WAVEFRONT && mode != Mode.COMBINED)
            throw new IllegalArgumentException("prism.transport=wavefront requires prism.restir=combined");
        if (mode == Mode.COMBINED) {
            int glass = scene[scene.length - 4];
            var records = new TileRecords(hasEmitters, scene[glass] > 0, TransportTables.hasSubsurface(scene));
            long budget = historyBudget(maxBytes);
            for (int tile = TransportSettings.ADAPTIVE ? 2 : 1; tile <= 16; tile *= 2) {
                long tiles = Math.ceilDiv(width, tile) * (long)Math.ceilDiv(height, tile);
                long bytes = 32L * (4 + tiles * records.count);
                if (TransportSettings.SPATIAL) bytes += 16L * SPATIAL_RECORDS * tiles;
                if (bytes <= budget) return new ReservoirLayout(mode, tile, bytes, records.defines.toString());
            }
            throw new IllegalArgumentException("Combined reservoir history exceeds the device or historyMiB budget");
        }
        if (mode == Mode.INDEPENDENT || (mode == Mode.DI && !hasEmitters)) {
            var defines = new StringBuilder();
            if (TransportSettings.UNIFIED) {
                TransportSettings.define(defines, "PRISM_INDEPENDENT", true);
                TransportSettings.define(defines, "PRISM_AREA", TransportSettings.AREA);
                TransportSettings.define(defines, "PRISM_SSS", TransportTables.hasSubsurface(scene));
            }
            if (TransportSettings.REALTIME && TransportSettings.option("guiding", true)) {
                // Two banks. Each cell has a key, a count, two direct light
                // scores and eight directional masses. No stored radiance.
                long bytesPerCell = 2L * 3 * 16;
                int cells = Integer.highestOneBit((int)Math.min(65536, historyBudget(maxBytes) / bytesPerCell));
                if (cells > 0) {
                    defines.append("#define PRISM_GUIDE_CELLS ").append(cells).append("u\n");
                    return new ReservoirLayout(Mode.GUIDED, 0, cells * bytesPerCell, defines.toString());
                }
            }
            return new ReservoirLayout(Mode.INDEPENDENT, 0, 16, defines.toString());
        }
        if (mode == Mode.FOG) {
            long bytes = 32L * ((width + 1L) / 2) * ((height + 1L) / 2);
            boolean enabled = oldFogSwitch == null || Boolean.parseBoolean(oldFogSwitch);
            if (enabled && bytes <= maxBytes) return new ReservoirLayout(mode, 2, bytes);
            return new ReservoirLayout(mode, 0, 16);
        }
        if (mode == Mode.SCENE || mode == Mode.DI) {
            // The four camera vectors in each bank describe the actual source dispatch.
            for (int tile = 1; tile <= 2; tile++) {
                long records = ((width + tile - 1L) / tile) * ((height + tile - 1L) / tile);
                long bytes = 32L * (4 + (mode == Mode.DI ? 2 : 1)*records);
                if (bytes <= maxBytes) return new ReservoirLayout(mode, tile, bytes);
            }
            System.out.println("PRISM_RESTIR_FALLBACK reason=history exceeds maxStorageBufferRange");
        }
        // Binding 11 is statically referenced even with sampling history disabled.
        return new ReservoirLayout(Mode.INDEPENDENT, 0, 16);
    }

    /** DI uses modes 3 and 4. Scene replay uses 1 and 2. */
    int shaderMode() {
        if (combined()) return 4 + tileSize;
        return mode == Mode.FOG ? -1 : mode == Mode.DI ? 2 + tileSize : tileSize;
    }
}
