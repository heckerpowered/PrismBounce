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
public class OrderedGen {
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
        long seed=args.length>4 ? Long.parseLong(args[4]) : 123456789L;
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
            var ordered = new java.util.ArrayList<ChunkPos>();
            for (String line : Files.readAllLines(Path.of(args[2]))) {
                var xz = line.split(" ");
                ordered.add(new ChunkPos(Integer.parseInt(xz[0]), Integer.parseInt(xz[1])));
            }
            String step = args.length > 5 ? args[5] : "all";
            switch (step) {
                case "all" -> OrderedDecoration.prepare(world,ordered);
                case "features" -> OrderedDecoration.prepare(world,ordered,ChunkStatus.FEATURES);
                case "initialize_light" -> OrderedDecoration.prepare(world,ordered,ChunkStatus.INITIALIZE_LIGHT);
                case "light" -> OrderedDecoration.prepare(world,ordered,ChunkStatus.LIGHT);
                case "full" -> {}
                default -> throw new IllegalArgumentException("Unexpected step " + step);
            }
            if (step.equals("all") || step.equals("full")) {
                var cursor=new BlockPos.MutableBlockPos();
                var opaque = java.util.Set.of(net.minecraft.world.level.block.Blocks.STONE, net.minecraft.world.level.block.Blocks.DIRT, net.minecraft.world.level.block.Blocks.GRASS_BLOCK, net.minecraft.world.level.block.Blocks.COARSE_DIRT, net.minecraft.world.level.block.Blocks.PODZOL, net.minecraft.world.level.block.Blocks.GRAVEL,net.minecraft.world.level.block.Blocks.SAND, net.minecraft.world.level.block.Blocks.SNOW_BLOCK, net.minecraft.world.level.block.Blocks.DEEPSLATE,net.minecraft.world.level.block.Blocks.GRANITE,net.minecraft.world.level.block.Blocks.ANDESITE,net.minecraft.world.level.block.Blocks.DIORITE,net.minecraft.world.level.block.Blocks.CLAY);
                try(var out=new DataOutputStream(new BufferedOutputStream(Files.newOutputStream(Path.of(args[3]))))){
                    int count=0;
                    for (var pos : ordered) {
                        int cx=pos.x(), cz=pos.z();
                        var chunk=world.getChunk(cx,cz);
                        out.writeInt(cx);out.writeInt(cz);
                        for(int dz=0;dz<16;dz++) for(int dx=0;dx<16;dx++){
                            int top=chunk.getHeight(Heightmap.Types.WORLD_SURFACE,dx,dz);
                            int ground=top;
                            while(ground>=world.getMinY() && !opaque.contains(chunk.getBlockState(cursor.set((cx<<4)+dx,ground,(cz<<4)+dz)).getBlock())) ground--;
                            out.writeShort(top);out.writeShort(ground);
                        }
                        OrderedDecoration.finishBatch(world, ++count, ChunkStatus.FULL);
                        if (count%200==0) System.out.println("HEIGHT_CHUNKS "+count);
                    }
                }
            }
            if (!step.equals("all")) OrderedDecoration.flush(world);
            server.saveEverything(true,true,true);
        }
        Util.shutdownExecutors();
        Util.shutdownTimeSource();
        System.out.println("PRISM_ORACLE_COMPLETE "+root);
        // This is a standalone CLI; the server and all output streams are already closed.
        System.exit(0);
    }
}
