import java.io.*;
import java.nio.*;
import java.nio.file.*;
import java.util.*;
import java.util.stream.IntStream;
import java.util.zip.ZipFile;
import net.minecraft.SharedConstants;
import net.minecraft.core.BlockPos;
import net.minecraft.core.registries.Registries;
import net.minecraft.data.registries.VanillaRegistries;
import net.minecraft.server.Bootstrap;
import net.minecraft.world.level.*;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.level.levelgen.*;
import net.minecraft.world.level.levelgen.presets.WorldPresets;

/** Samples only one quart-biome at each finest PFT density-column center; creates no chunks. */
public final class SparseClimate {
    public static void main(String[] args) throws Exception {
        if(args.length!=3)throw new IllegalArgumentException("FIELD.pft CLIENT.jar OUTPUT_DIRECTORY");
        SharedConstants.tryDetectVersion();Bootstrap.bootStrap();
        if(!SharedConstants.getCurrentVersion().name().equals("26.3"))throw new IOException("Expected 26.3");
        var pft=ByteBuffer.wrap(Files.readAllBytes(Path.of(args[0]))).order(ByteOrder.LITTLE_ENDIAN);
        if(pft.getInt()!=0x31544650)throw new IOException("Expected PFT1");
        long seed=pft.getLong();
        int x0=pft.getInt(),z0=pft.getInt(),pitch=pft.getInt(),count=pft.getInt(),minY=pft.getInt(),height=pft.getInt();
        if(height!=384 || minY!=-64 || count<1 || pft.remaining()!=count*count*48)throw new IOException("Unsupported PFT1");
        byte[] masks=pft.array();
        var root=Path.of(args[2]);
        Files.createDirectories(root);
        try(var assets=new ZipFile(args[1])){
            GrassColor.init(GenerateOracle.colorMap(assets,"grass"));
            FoliageColor.init(GenerateOracle.colorMap(assets,"foliage"));
        }
        var reg=VanillaRegistries.createWorldLookup();
        var settings=reg.lookupOrThrow(Registries.NOISE_SETTINGS).getOrThrow(NoiseGeneratorSettings.OVERWORLD).value();
        var random=RandomState.create(reg.lookupOrThrow(Registries.NOISE),seed,settings);
        var source=WorldPresets.getNormalOverworld(reg).generator().getBiomeSource();
        var resolvers=ThreadLocal.withInitial(()->source.createCachingResolver(random));
        var biomes=reg.lookupOrThrow(Registries.BIOME).listElements().sorted(Comparator.comparing(b->b.key().identifier().toString())).toList();
        var index=new IdentityHashMap<Biome,Integer>();
        var climate=Biome.class.getDeclaredField("climateSettings");climate.setAccessible(true);
        var tempMethod=Biome.class.getDeclaredMethod("getTemperature",BlockPos.class,int.class);
        tempMethod.setAccessible(true);
        var lookup=java.lang.invoke.MethodHandles.lookup().unreflect(tempMethod);
        try(var writer=Files.newBufferedWriter(root.resolve("biomes.tsv"))){
            for(var ref:biomes){
                var b=ref.value();index.put(b,index.size());
                var climateSettings=climate.get(b);
                var downfall=climateSettings.getClass().getDeclaredMethod("downfall");downfall.setAccessible(true);
                writer.write(ref.key().identifier()+"\t"+b.getBaseTemperature()+"\t"+downfall.invoke(climateSettings)+"\n");
            }
        }
        byte[][] rows=new byte[count][];
        int sea=settings.seaLevel();
        IntStream.range(0,count).parallel().forEach(z->{
            var resolve=resolvers.get();
            var row=ByteBuffer.allocate(count*21).order(ByteOrder.BIG_ENDIAN);
            var p=new BlockPos.MutableBlockPos();
            for(int x=0;x<count;x++){
                int y=minY-1,offset=36+(z*count+x)*48;
                for(int band=47;band>=0;band--){int bits=masks[offset+band]&255;if(bits!=0){y=minY+band*8+31-Integer.numberOfLeadingZeros(bits);break;}}
                int bx=x0+x*pitch+pitch/2, bz=z0+z*pitch+pitch/2, by=Math.max(minY,y);
                var biome=resolve.getNoiseBiome(bx>>2,by>>2,bz>>2).value();
                p.set(bx,by,bz);
                float temp;
                try{temp=(float)lookup.invokeExact(biome,(BlockPos)p,sea);}
                catch(Throwable e){throw new IllegalStateException(e);}
                int rain=switch(biome.getPrecipitationAt(p,sea)){case NONE->0;case RAIN->1;case SNOW->2;};
                row.putShort((short)y).putShort(index.get(biome).shortValue()).putFloat(temp).put((byte)rain)
                    .putInt(biome.getGrassColor(bx,bz)&0xffffff).putInt(biome.getFoliageColor()&0xffffff).putInt(biome.getWaterColor()&0xffffff);
            }
            rows[z]=row.array();
        });
        try(var out=new BufferedOutputStream(Files.newOutputStream(root.resolve("climate.bin")))){for(var row:rows)out.write(row);}
        System.out.println("PRISM_SPARSE_CLIMATE columns="+count*count+" sea_level="+sea);
    }
}
