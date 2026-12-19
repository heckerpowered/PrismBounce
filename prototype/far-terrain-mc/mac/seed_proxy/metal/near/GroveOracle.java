import com.mojang.serialization.Lifecycle;
import java.io.*;
import java.nio.file.*;
import java.util.Optional;
import java.util.zip.ZipFile;
import javax.imageio.ImageIO;
import net.minecraft.SharedConstants;
import net.minecraft.commands.arguments.blocks.BlockStateParser;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.commands.Commands;
import net.minecraft.core.BlockPos;
import net.minecraft.core.MappedRegistry;
import net.minecraft.core.registries.Registries;
import net.minecraft.gametest.framework.GameTestServer;
import net.minecraft.server.*;
import net.minecraft.server.packs.repository.*;
import net.minecraft.server.permissions.LevelBasedPermissionSet;
import net.minecraft.util.Util;
import net.minecraft.world.level.*;
import net.minecraft.world.level.chunk.status.ChunkStatus;
import net.minecraft.world.level.dimension.LevelStem;
import net.minecraft.world.level.levelgen.*;
import net.minecraft.world.level.levelgen.presets.WorldPresets;
import net.minecraft.world.level.storage.*;

/** Generates a fresh offline 26.3 Overworld with the normal chunk pipeline and writes a surface biome sidecar. */
public class GroveOracle {
    static int[] colorMap(ZipFile assets, String name) throws IOException {
        var path="assets/minecraft/textures/colormap/"+name+".png";
        try(var stream=assets.getInputStream(assets.getEntry(path))) {
            var map=ImageIO.read(stream);
            if(map.getWidth()!=256 || map.getHeight()!=256)throw new IOException("Invalid colormap "+path);
            return map.getRGB(0,0,256,256,null,0,256);
        }
    }
    static void writeDefaults(Path path) throws IOException {
        try(var out=Files.newBufferedWriter(path)){
            for(var block:BuiltInRegistries.BLOCK){
                out.write(BlockStateParser.serialize(block.defaultBlockState()));
                out.newLine();
            }
        }
    }
    public static void main(String[] args) throws Exception {
        SharedConstants.tryDetectVersion();
        Bootstrap.bootStrap();
        if(!SharedConstants.getCurrentVersion().name().equals("26.3"))throw new IOException("Expected 26.3");
        Path root=Path.of(args[0]).toAbsolutePath();
        long seed=123456789L;
        try(var assets=new ZipFile(args[1])){
            GrassColor.init(colorMap(assets,"grass"));
            FoliageColor.init(colorMap(assets,"foliage"));
        }
        var storage=LevelStorageSource.createDefault(root).validateAndCreateAccess("world");
        var packs=ServerPacksSource.createPackRepository(storage);
        var config=WorldDataConfiguration.DEFAULT;
        var levelSettings=new LevelSettings("Prism terrain oracle",GameType.CREATIVE,LevelSettings.DifficultySettings.DEFAULT,true,config);
        var init=new WorldLoader.InitConfig(new WorldLoader.PackConfig(packs,config,true,false),Commands.CommandSelection.DEDICATED,LevelBasedPermissionSet.OWNER);
        WorldStem stem=Util.blockUntilDone(executor->WorldLoader.load(init,ctx->{
            var empty=new MappedRegistry<LevelStem>(Registries.LEVEL_STEM,Lifecycle.stable()).freeze();
            var dims=ctx.datapackWorldRegistries().lookupOrThrow(Registries.WORLD_PRESET).getOrThrow(WorldPresets.NORMAL).value().createWorldDimensions();
            var baked=dims.bake(empty);
            var levelData=new PrimaryLevelData(levelSettings,baked.specialWorldProperty(),baked.lifecycle());
            var data=new LevelDataAndDimensions.WorldDataAndGenSettings(levelData,new WorldGenSettings(new WorldOptions(seed,true,false),dims));
            return new WorldLoader.DataLoadOutput<>(data,baked.dimensionsRegistryAccess());
        },WorldStem::new,Util.backgroundExecutor(),executor)).get();
        // GameTest's public factory fixes its preset to flat. Supply the same server shell with the requested normal WorldStem.
        var constructor=GameTestServer.class.getDeclaredConstructor(Thread.class,LevelStorageSource.LevelStorageAccess.class,
                PackRepository.class,WorldStem.class,Optional.class,boolean.class,int.class);
        constructor.setAccessible(true);
        try(GameTestServer server=constructor.newInstance(Thread.currentThread(),storage,packs,stem,Optional.empty(),false,1)){
            var initialize=GameTestServer.class.getDeclaredMethod("initServer");
            initialize.setAccessible(true);
            initialize.invoke(server);
            var world=server.overworld();
            if(world.getSeed()!=seed)throw new IOException("World seed mismatch");
            var gen=world.getChunkSource().getGenerator();
            var features=world.registryAccess().lookupOrThrow(Registries.PLACED_FEATURE);
            var field=net.minecraft.world.level.chunk.ChunkGenerator.class.getDeclaredField("featuresPerStep");
            field.setAccessible(true);
            var steps=(java.util.List<net.minecraft.world.level.biome.FeatureSorter.StepFeatureData>)((java.util.function.Supplier<?>)field.get(gen)).get();
            int step=-1,index=-1;
            net.minecraft.world.level.levelgen.placement.PlacedFeature grove=null;
            for(int s=0;s<steps.size();s++) for(int k=0;k<steps.get(s).features().size();k++){
                var f=steps.get(s).features().get(k);
                if(features.getKey(f).toString().equals("minecraft:trees_grove")){step=s;index=k;grove=f;}
            }
            if(grove==null)throw new IllegalStateException("missing trees_grove");
            Files.writeString(root.resolve("feature.txt"),step+" "+index);
            var run=new WorldgenRandom(new XoroshiroRandomSource(0L));
            var base=new BlockPos(0,248,0);var cursor=new BlockPos.MutableBlockPos();
            var logs=net.minecraft.world.level.block.Blocks.SPRUCE_LOG;
            var leaves=net.minecraft.world.level.block.Blocks.SPRUCE_LEAVES;
            var air=net.minecraft.world.level.block.Blocks.AIR.defaultBlockState();
            // One isolated feature invocation. Preserve vanilla decision order and compare the next RNG result as well as blocks.
            try(var out=new DataOutputStream(new BufferedOutputStream(Files.newOutputStream(Path.of(args[3]))))){
                for(String line:Files.readAllLines(Path.of(args[2]))){
                    String[] loc=line.split(" ");int cx=Integer.parseInt(loc[0]),cz=Integer.parseInt(loc[1]),mode=Integer.parseInt(loc[2]);
                    var origin=new BlockPos(cx*16,-64,cz*16);
                    long salt=run.setDecorationSeed(seed,origin.getX(),origin.getZ());run.setFeatureSeed(salt,index,step);
                    var count=new java.util.ArrayList<BlockPos>();grove.placement().get(0).modify(null,run,origin,count::add);
                    var attempt=new java.util.ArrayList<BlockPos>();grove.placement().get(1).modify(null,run,count.getFirst(),attempt::add);
                    for(int dy=0;dy<16;dy++)for(int dz=-4;dz<=4;dz++)for(int dx=-4;dx<=4;dx++){
                        cursor.setWithOffset(base,dx,dy,dz);
                        if(!world.getBlockState(cursor).isAir())world.setBlock(cursor,air,2);
                    }
                    world.setBlock(base.below(),(mode==2?net.minecraft.world.level.block.Blocks.STONE:net.minecraft.world.level.block.Blocks.SNOW_BLOCK).defaultBlockState(),2);
                    if(mode==1)world.setBlock(base.above(3),net.minecraft.world.level.block.Blocks.STONE.defaultBlockState(),2);
                    boolean success=grove.feature().value().place(world,gen,run,base);
                    out.writeInt(count.size());out.writeInt(attempt.getFirst().getX());out.writeInt(attempt.getFirst().getZ());
                    out.writeInt(success?1:0);out.writeInt(run.nextInt());
                    for(int dy=0;dy<16;dy++)for(int dz=-4;dz<=4;dz++)for(int dx=-4;dx<=4;dx++){
                        var state=world.getBlockState(cursor.setWithOffset(base,dx,dy,dz));
                        out.writeByte(state.is(logs)?1:state.is(leaves)?2:0);
                    }
                }
            }
            server.saveEverything(true,true,true);
        }
        Util.shutdownExecutors();
        Util.shutdownTimeSource();
        System.out.println("PRISM_ORACLE_COMPLETE "+root);
        // This is a standalone CLI; the server and all output streams are already closed.
        System.exit(0);
    }
}
