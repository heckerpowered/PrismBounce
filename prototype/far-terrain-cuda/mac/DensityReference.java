package mccuda.oracle;

import java.nio.file.Files;
import java.nio.file.Path;
import net.minecraft.SharedConstants;
import net.minecraft.server.Bootstrap;
import net.minecraft.world.level.levelgen.Beardifier;
import net.minecraft.world.level.levelgen.NoiseChunk;
import net.minecraft.world.level.levelgen.RandomState;
import net.minecraft.world.level.levelgen.blending.Blender;
import net.minecraft.world.level.levelgen.densityfunction.DensityVolume;

/** Dense independent reference, one little-endian bit per block, ordered z, x, y. */
public final class DensityReference {
    public static void main(String[] args) throws Exception {
        long seed = Long.parseLong(args[0]);
        int x0 = Integer.parseInt(args[1]), z0 = Integer.parseInt(args[2]);
        int span = Integer.parseInt(args[3]);
        if ((x0 | z0 | span) % 16 != 0 || span <= 0) throw new IllegalArgumentException("chunk alignment");
        SharedConstants.tryDetectVersion();
        Bootstrap.bootStrap();
        if (!Main.MC_VERSION.equals(SharedConstants.getCurrentVersion().name())) throw new IllegalStateException("version");
        var vanilla = new Main.Vanilla();
        var settings = vanilla.overworld;
        var picker = ChunkDump.fluidPicker(settings);
        var state = RandomState.create(vanilla.noises, seed, settings);
        int height = settings.noiseSettings().height(), minY = settings.noiseSettings().minY();
        byte[] mask = new byte[Math.multiplyExact(span * (height / 8), span)];
        for (int cz = 0; cz < span; cz += 16) for (int cx = 0; cx < span; cx += 16) {
            var volume = new DensityVolume(16, height, 16, x0 + cx, minY, z0 + cz);
            try (var chunk = new NoiseChunk(state, Beardifier.EMPTY, settings, picker, Blender.empty(), volume);
                 var density = chunk.cachingSamplers().get(settings.noiseRouter().finalDensity()).sampleVolume(volume)) {
                for (int z = 0; z < 16; z++) for (int x = 0; x < 16; x++) {
                    int offset = ((cz + z) * span + cx + x) * (height / 8);
                    for (int y = 0; y < height; y++) {
                        if (density.get(volume.indexUnchecked(x, y, z)) > 0)
                            mask[offset + y / 8] |= (byte) (1 << (y % 8));
                    }
                }
            }
        }
        Files.write(Path.of(args[4]), mask);
        System.out.printf("%d chunks, y=[%d,%d), %,d bytes%n", span * span / 256, minY, minY + height, mask.length);
    }
}
