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
public class GenerateOracle {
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
        if(args.length==2 && args[0].equals("--defaults")){
            writeDefaults(Path.of(args[1]));
            return;
        }
        boolean surface=args.length==8 && args[7].equals("--surface");
        if(args.length!=6 && !surface)throw new IllegalArgumentException("NEW_OUTPUT_DIR CLIENT_JAR SEED X Z WIDTH [DEPTH --surface]");
        Path root=Path.of(args[0]).toAbsolutePath();
        if(Files.exists(root.resolve("world")))throw new IOException("Output world must be new");
        Files.createDirectories(root);
        long seed=Long.parseLong(args[2]);
        int x0=Integer.parseInt(args[3]), z0=Integer.parseInt(args[4]), span=Integer.parseInt(args[5]);
        int depth=surface?Integer.parseInt(args[6]):span;
        if((x0|z0|span|depth)%16!=0 || span<=0 || depth<=0)throw new IllegalArgumentException("Chunk-aligned bounds required");
        writeDefaults(root.resolve("default-states.txt"));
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
            var cursor=new BlockPos.MutableBlockPos();
            if(surface)SurfaceExport.write(root,world,x0,z0,span,depth);
            else try(var biomeOut=new DataOutputStream(new BufferedOutputStream(Files.newOutputStream(root.resolve("biomes.bin"))))){
                for(int cz=z0>>4;cz<(z0+span)>>4;cz++){
                    for(int cx=x0>>4;cx<(x0+span)>>4;cx++){
                        world.getChunkSource().getChunk(cx,cz,ChunkStatus.FULL,true);
                        for(int dz=0;dz<16;dz++)for(int dx=0;dx<16;dx++){
                            int x=(cx<<4)+dx,z=(cz<<4)+dz;
                            int y=world.getHeight(Heightmap.Types.WORLD_SURFACE,x,z)-1;
                            var biome=world.getBiome(cursor.set(x,y,z));
                            biomeOut.writeUTF(biome.unwrapKey().orElseThrow().identifier().toString());
                            var b=biome.value();
                            biomeOut.writeInt(b.getGrassColor(x,z)&0xffffff);
                            biomeOut.writeInt(b.getFoliageColor()&0xffffff);
                            biomeOut.writeInt(b.getWaterColor()&0xffffff);
                        }
                    }
                    System.out.println("PRISM_FULL row="+cz);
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
