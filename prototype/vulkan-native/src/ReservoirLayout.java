package prism.primary;

/** Binding 11 has two banks of 16-byte records owned by one renderer. */
record ReservoirLayout(Mode mode, int tileSize, long bytes) {
    enum Mode { SCENE, INDEPENDENT, FOG, REALTIME }

    static ReservoirLayout choose(int width, int height, long maxBytes) {
        String oldFogSwitch = System.getProperty("prism.fog.resampling");
        String requested = System.getProperty("prism.restir", oldFogSwitch == null ? "scene" : "fog");
        Mode mode = switch (requested) {
            case "scene" -> Mode.SCENE;
            case "realtime" -> Mode.REALTIME;
            case "independent" -> Mode.INDEPENDENT;
            case "fog" -> Mode.FOG;
            default -> throw new IllegalArgumentException("prism.restir must be scene, realtime, independent or fog");
        };
        if (mode == Mode.FOG) {
            long bytes = 32L * ((width + 1L) / 2) * ((height + 1L) / 2);
            boolean enabled = oldFogSwitch == null || Boolean.parseBoolean(oldFogSwitch);
            if (enabled && bytes <= maxBytes) return new ReservoirLayout(mode, 2, bytes);
            return new ReservoirLayout(mode, 0, 16);
        }
        if (mode == Mode.SCENE || mode == Mode.REALTIME) {
            // The four camera vectors in each bank describe the actual source dispatch.
            for (int tile = 1; tile <= 2; tile++) {
                long records = ((width + tile - 1L) / tile) * ((height + tile - 1L) / tile);
                long bytes = 32L * (4 + records);
                if (bytes <= maxBytes) return new ReservoirLayout(mode, tile, bytes);
            }
            System.out.println("PRISM_RESTIR_FALLBACK reason=history exceeds maxStorageBufferRange");
            if (mode == Mode.REALTIME) return new ReservoirLayout(mode, 0, 16);
        }
        // Binding 11 is statically referenced even with sampling history disabled.
        return new ReservoirLayout(Mode.INDEPENDENT, 0, 16);
    }

    /** Negative selects the original fog estimator, zero independent paths, positive the history tile size. */
    int shaderMode() {
        return mode == Mode.FOG ? -1 : tileSize;
    }
}
