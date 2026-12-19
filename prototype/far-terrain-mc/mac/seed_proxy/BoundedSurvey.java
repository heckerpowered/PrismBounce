import java.io.*;
import java.nio.*;
import java.lang.invoke.*;
import java.util.function.Predicate;
import net.minecraft.world.level.block.state.BlockState;
import org.apache.commons.lang3.mutable.MutableObject;
import javax.imageio.ImageIO;
import java.nio.file.*;
import java.util.*;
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

/** Stateless seed queries. H returns a top or a conservative upper bound below the requested floor. */
public class BoundedSurvey {
    // Match 26.3's descending getBaseHeight search, retaining the state at the first
    // non-air block. A null MutableObject prevents allocation of a block-state column.
    private static final MethodHandle SEARCH_TOP;
    static {
        try {
            var cls=NoiseBasedChunkGenerator.class;
            var signature=MethodType.methodType(OptionalInt.class,LevelHeightAccessor.class,RandomState.class,int.class,int.class,MutableObject.class,Predicate.class);
            SEARCH_TOP=MethodHandles.privateLookupIn(cls,MethodHandles.lookup()).findVirtual(cls,"iterateNoiseColumn",signature);
        } catch(ReflectiveOperationException e){throw new ExceptionInInitializerError(e);}
    }
    private static final class FirstSurface implements Predicate<BlockState> {
        boolean wet;
        public boolean test(BlockState block){
            if(block.isAir())return false;
            wet=!block.getFluidState().isEmpty();
            return true;
        }
    }
    private static boolean surfaceIsWet(NoiseBasedChunkGenerator gen,LevelHeightAccessor height,RandomState state,int x,int y,int z){
        var predicate=new FirstSurface();
        try {
            OptionalInt surface=(OptionalInt)SEARCH_TOP.invokeExact(gen,height,state,x,z,(MutableObject<?>)null,(Predicate<?>)predicate);
            if(surface.orElse(height.getMinY())!=y+1)throw new IllegalStateException("Surface height disagrees at "+x+","+z);
        } catch(Throwable e){throw new IllegalStateException("Cannot read surface fluid",e);}
        return predicate.wet;
    }
    public static void main(String[] args) throws Exception {
        SharedConstants.tryDetectVersion();
        Bootstrap.bootStrap();
        try (var assets = new ZipFile(args[0]); var png=assets.getInputStream(assets.getEntry("assets/minecraft/textures/colormap/grass.png"))) {
            var image=ImageIO.read(png);
            if(image.getWidth()!=256 || image.getHeight()!=256)throw new IOException("Invalid grass colour map");
            GrassColor.init(image.getRGB(0,0,256,256,null,0,256));
        }
        var lookup = VanillaRegistries.createWorldLookup();
        var settings = lookup.lookupOrThrow(Registries.NOISE_SETTINGS).getOrThrow(NoiseGeneratorSettings.OVERWORLD).value();
        var state = RandomState.create(lookup.lookupOrThrow(Registries.NOISE), Long.parseLong(args[1]), settings);
        var generator = WorldPresets.getNormalOverworld(lookup).generator();
        var biomes = lookup.lookupOrThrow(Registries.BIOME).listElements().sorted(Comparator.comparing(b -> b.key().identifier().toString())).toList();
        var ids = new IdentityHashMap<Biome, Integer>();
        for (var entry : biomes) ids.put(entry.value(), ids.size());
        var resolver = ThreadLocal.withInitial(() -> generator.getBiomeSource().createCachingResolver(state));
        var bands = new LevelHeightAccessor[24];
        for (int i=0;i<bands.length;i++) bands[i]=LevelHeightAccessor.create(-64+16*i,384-16*i);
        System.out.println("SURVEY_READY");
        var input = new BufferedReader(new InputStreamReader(System.in));
        for (String line; (line=input.readLine())!=null;) {
            String[] cmd=line.split("\t");
            boolean heights=cmd[0].equals("H");
            if (!heights && !cmd[0].equals("M")) throw new IOException("Unknown query");
            var data=ByteBuffer.wrap(Files.readAllBytes(Path.of(cmd[1])));
            int stride=12, count=data.capacity()/stride;
            if (count*stride!=data.capacity()) throw new IOException("Truncated query");
            var result=ByteBuffer.allocate(count*(heights?2:8));
            for (int start=0;start<count;start+=4096) {
                IntStream.range(start,Math.min(start+4096,count)).parallel().forEach(i->{
                    int x=data.getInt(i*stride), z=data.getInt(i*stride+4);
                    int value=data.getInt(i*stride+8);
                    var band=heights?bands[(value+64)/16]:bands[0];
                    // A successful height probe supplied the exact top to the material pass.
                    int y=heights || value==Integer.MIN_VALUE ? generator.getBaseHeight(x,z,Heightmap.Types.WORLD_SURFACE_WG,band,state)-1 : value;
                    if (heights) {
                        result.putShort(i*2,(short)y);
                    } else {
                        var biome=resolver.get().getNoiseBiome(x>>2,y>>2,z>>2).value();
                        boolean wet=y>=-64 && y<settings.seaLevel() && surfaceIsWet((NoiseBasedChunkGenerator)generator,bands[0],state,x,y,z);
                        result.putShort(i*8,(short)y);
                        result.put(i*8+2,ids.get(biome).byteValue());
                        result.put(i*8+3,(byte)(wet?1:0));
                        result.putInt(i*8+4,biome.getGrassColor(x,z)&0xffffff);
                    }
                });
            }
            Files.write(Path.of(cmd[2]),result.array());
            System.out.println("SURVEY_DONE "+count);
        }
        System.exit(0);
    }
}
