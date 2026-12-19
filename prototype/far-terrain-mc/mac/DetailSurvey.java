import java.nio.*;
import java.nio.file.*;
import java.util.Comparator;
import java.util.IdentityHashMap;
import java.util.stream.IntStream;
import java.util.zip.ZipFile;
import net.minecraft.SharedConstants;
import net.minecraft.core.registries.Registries;
import net.minecraft.data.registries.VanillaRegistries;
import net.minecraft.server.Bootstrap;
import net.minecraft.world.level.*;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.level.levelgen.*;
import net.minecraft.world.level.levelgen.presets.WorldPresets;

/**
 * Samples base terrain for the normal 26.3 Overworld. The input is big-endian int X/Z pairs.
 * Each output record holds a signed short top Y, one byte each for sorted biome ID and wet
 * surface, then the RGB grass tint as an int. Below sea level a real block state resolves water.
 */
public class DetailSurvey {
    public static void main(String[] args) throws Exception {
        if (args.length < 3 || args.length > 4) throw new IllegalArgumentException("Expected coordinates, output, client assets jar and optional seed");
        SharedConstants.tryDetectVersion();
        if (!SharedConstants.getCurrentVersion().name().equals("26.3")) throw new IllegalArgumentException("Expected Minecraft 26.3");
        Bootstrap.bootStrap();
        long seed = args.length == 4 ? Long.parseLong(args[3]) : 123456789L;
        try (var assets = new ZipFile(args[2])) {
            GrassColor.init(GenerateOracle.colorMap(assets, "grass"));
        }
        var reg = VanillaRegistries.createWorldLookup();
        var settings = reg.lookupOrThrow(Registries.NOISE_SETTINGS).getOrThrow(NoiseGeneratorSettings.OVERWORLD).value();
        var noise = RandomState.create(reg.lookupOrThrow(Registries.NOISE), seed, settings);
        var gen = WorldPresets.getNormalOverworld(reg).generator();
        var height = LevelHeightAccessor.create(-64, 384);
        var resolver = ThreadLocal.withInitial(() -> gen.getBiomeSource().createCachingResolver(noise));
        var biomes = reg.lookupOrThrow(Registries.BIOME).listElements().sorted(Comparator.comparing(b -> b.key().identifier().toString())).toList();
        var ids = new IdentityHashMap<Biome, Integer>();
        for (var entry : biomes) ids.put(entry.value(), ids.size());
        var input = Files.readAllBytes(Path.of(args[0]));
        if (input.length % 8 != 0 || biomes.size() > 256) throw new IllegalArgumentException("Unsupported query data");
        var xy = ByteBuffer.wrap(input).asIntBuffer();
        var out = ByteBuffer.allocate(xy.capacity() / 2 * 8);
        for (int first = 0; first < xy.capacity() / 2; first += 8192) {
            IntStream.range(first, Math.min(first + 8192, xy.capacity() / 2)).parallel().forEach(i -> {
                int x = xy.get(i * 2), z = xy.get(i * 2 + 1);
                int y = gen.getBaseHeight(x, z, Heightmap.Types.WORLD_SURFACE_WG, height, noise) - 1;
                var biome = resolver.get().getNoiseBiome(x >> 2, y >> 2, z >> 2).value();
                boolean fluid = y < settings.seaLevel() && !gen.getBaseColumn(x, z, height, noise).getBlock(y).getFluidState().isEmpty();
                int offset = i * 8;
                out.putShort(offset, (short)y);
                out.put(offset + 2, ids.get(biome).byteValue());
                out.put(offset + 3, (byte)(fluid ? 1 : 0));
                out.putInt(offset + 4, biome.getGrassColor(x, z) & 0xffffff);
            });
            if (first % 262144 == 0) System.out.println("Sampled " + first + " / " + xy.capacity()/2);
        }
        Files.write(Path.of(args[1]), out.array());
        System.exit(0);
    }
}
