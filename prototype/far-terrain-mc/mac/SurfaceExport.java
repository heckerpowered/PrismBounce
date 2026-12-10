import java.io.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.commands.arguments.blocks.BlockStateParser;
import net.minecraft.core.BlockPos;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.tags.BlockTags;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.SnowLayerBlock;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.chunk.status.ChunkStatus;
import net.minecraft.world.level.levelgen.Heightmap;

/** Stream actual decorated column samples; bounding volume memory stays with the native chunk generator. */
final class SurfaceExport {
    static float topOffset(BlockState s) {
        if (s.is(Blocks.SNOW)) return s.getValue(SnowLayerBlock.LAYERS)/8f;
        if (s.is(Blocks.WATER) || s.is(Blocks.LAVA)) return s.getFluidState().getOwnHeight();
        return s.isAir() ? 0f : 1f;
    }

    static int traits(BlockState s) {
        if (s.is(BlockTags.LEAVES)) return 2;
        if (s.is(BlockTags.LOGS)) return 4;
        if (s.is(Blocks.SNOW)) return 8;
        return s.isSolidRender() || s.is(Blocks.WATER) || s.is(Blocks.LAVA) || s.is(Blocks.ICE) || s.is(Blocks.POWDER_SNOW) ? 1 : 0;
    }

    static void writeTraits(Path out) throws IOException {
        try(var writer=Files.newBufferedWriter(out)){
            for(var block:BuiltInRegistries.BLOCK) for(var s:block.getStateDefinition().getPossibleStates()){
                writer.write(BlockStateParser.serialize(s)+"\t"+traits(s)+"\t"+topOffset(s));
                writer.newLine();
            }
        }
    }

    static void write(Path root,ServerLevel level,int x0,int z0,int width,int depth) throws IOException {
        writeTraits(root.resolve("surface-traits.tsv"));
        var palette=new LinkedHashMap<BlockState,Integer>();
        var biomes=new LinkedHashMap<String,Integer>();
        var pos=new BlockPos.MutableBlockPos();
        try(var out=new DataOutputStream(new BufferedOutputStream(Files.newOutputStream(root.resolve("surface.partial"))))) {
            for(int cz=z0>>4;cz<(z0+depth)>>4;cz++) for(int cx=x0>>4;cx<(x0+width)>>4;cx++) {
                var chunk=level.getChunkSource().getChunk(cx,cz,ChunkStatus.FULL,true);
                for(int dz=0;dz<16;dz++) for(int dx=0;dx<16;dx++) {
                    int x=cx*16+dx,z=cz*16+dz;
                    int high=level.getHeight(Heightmap.Types.WORLD_SURFACE,x,z)-1;
                    var top=chunk.getBlockState(pos.set(x,high,z));
                    var biome=level.getBiome(pos);
                    int ground=high, leafBase=320, snow=-32768;
                    var state=top;
                    while(ground>=level.getMinY()) {
                        state=chunk.getBlockState(pos.set(x,ground,z));
                        int trait=traits(state);
                        if(trait==2)leafBase=ground;
                        if(trait==8){snow=ground;}
                        else if(trait==1){
                            if(snow==ground+1){ground=snow;state=chunk.getBlockState(pos.setY(ground));}
                            break;
                        }
                        ground--;
                    }
                    if(ground<level.getMinY())throw new IOException("No ground at "+x+","+z);
                    out.writeShort(high);out.writeShort(ground);out.writeShort(leafBase);
                    out.writeShort(palette.computeIfAbsent(top,s->palette.size()));
                    out.writeShort(palette.computeIfAbsent(state,s->palette.size()));
                    out.writeShort(biomes.computeIfAbsent(biome.unwrapKey().orElseThrow().identifier().toString(),s->biomes.size()));
                    out.writeFloat(high+topOffset(top));out.writeFloat(ground+topOffset(state));
                    var b=biome.value();
                    out.writeInt(b.getGrassColor(x,z)&0xffffff);out.writeInt(b.getFoliageColor()&0xffffff);out.writeInt(b.getWaterColor()&0xffffff);
                }
            }
        }
        if(palette.size()>65536 || biomes.size()>65536)throw new IOException("Exceeded surface palette size");
        Files.write(root.resolve("surface-states.txt"),palette.keySet().stream().map(BlockStateParser::serialize).toList());
        Files.write(root.resolve("surface-biomes.txt"),new ArrayList<>(biomes.keySet()));
        Files.move(root.resolve("surface.partial"),root.resolve("surface.bin"));
    }
}
