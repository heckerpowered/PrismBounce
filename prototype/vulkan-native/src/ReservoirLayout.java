package prism.primary;

/** Binding 11 has two banks of 16-byte records owned by one renderer. */
record ReservoirLayout(Mode mode, int tileSize, long bytes) {
    enum Mode { DI, SCENE, INDEPENDENT, FOG, COMBINED }

    static final int COMBINED_RECORDS = 14;
    static final int SPATIAL_RECORDS = 6;
    boolean combined() { return mode == Mode.COMBINED; }

    static ReservoirLayout choose(int width, int height, long maxBytes, boolean hasEmitters) {
        String oldFogSwitch = System.getProperty("prism.fog.resampling");
        String requested = System.getProperty("prism.restir", oldFogSwitch != null ? "fog" : TransportSettings.UNIFIED ? "combined" : "di");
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
            int budgetMiB = Integer.getInteger("prism.historyMiB", 272);
            if (budgetMiB <= 0) throw new IllegalArgumentException("historyMiB must be positive");
            long budget = Math.min(maxBytes, budgetMiB * 1048576L);
            for (int tile = TransportSettings.ADAPTIVE ? 2 : 1; tile <= 16; tile *= 2) {
                long tiles = Math.ceilDiv(width, tile) * (long)Math.ceilDiv(height, tile);
                long bytes = 32L * (4 + tiles * COMBINED_RECORDS);
                if (TransportSettings.SPATIAL) bytes += 16L * SPATIAL_RECORDS * tiles;
                if (bytes <= budget) return new ReservoirLayout(mode, tile, bytes);
            }
            throw new IllegalArgumentException("Combined reservoir history exceeds the device or historyMiB budget");
        }
        if (mode == Mode.DI && !hasEmitters) return new ReservoirLayout(Mode.INDEPENDENT, 0, 16);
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
