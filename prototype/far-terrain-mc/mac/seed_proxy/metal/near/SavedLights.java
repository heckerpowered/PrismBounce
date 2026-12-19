package prism.fartest;

import it.unimi.dsi.fastutil.longs.Long2ObjectOpenHashMap;
import java.io.*;
import java.nio.file.*;
import java.util.zip.GZIPInputStream;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.renderer.chunk.RenderSectionRegion;
import net.minecraft.core.BlockPos;
import net.minecraft.core.SectionPos;
import net.minecraft.world.level.ColorResolver;
import net.minecraft.world.level.LightLayer;
import net.minecraft.world.level.block.entity.BlockEntity;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.chunk.DataLayer;
import net.minecraft.world.level.material.FluidState;

final class SavedLights {
    private final Long2ObjectOpenHashMap<DataLayer[]> values=new Long2ObjectOpenHashMap<>();
    SavedLights(Path path) throws IOException {
        try(var in=new DataInputStream(new BufferedInputStream(new GZIPInputStream(Files.newInputStream(path))))) {
            int count=in.readInt();
            for(int i=0;i<count;i++){
                long k=SectionPos.asLong(in.readInt(),in.readInt(),in.readInt());
                var pair=new DataLayer[2];
                for(int j=0;j<2;j++){
                    int tag=in.readUnsignedByte();
                    if(tag==255){byte[] bytes=new byte[2048];in.readFully(bytes);pair[j]=new DataLayer(bytes);}
                    else if(tag<=15)pair[j]=new DataLayer(tag);
                    else throw new IOException("Invalid light nibble");
                }
                if(values.put(k,pair)!=null)throw new IOException("Duplicate light section");
            }
            if(in.read()!=-1)throw new IOException("Trailing light data");
        }
    }
    RenderSectionRegion bind(ClientLevel level,RenderSectionRegion blocks){
        return new RenderSectionRegion(level,0,0,0,null){
            @Override public BlockState getBlockState(BlockPos pos){return blocks.getBlockState(pos);}
            @Override public FluidState getFluidState(BlockPos pos){return blocks.getFluidState(pos);}
            @Override public BlockEntity getBlockEntity(BlockPos pos){return blocks.getBlockEntity(pos);}
            @Override public int getBlockTint(BlockPos pos,ColorResolver resolver){return blocks.getBlockTint(pos,resolver);}
            @Override public int getBrightness(LightLayer layer,BlockPos pos){
                var pair=values.get(SectionPos.asLong(pos));if(pair==null)throw new IllegalStateException("Missing saved light at "+pos);
                return pair[layer==LightLayer.SKY?1:0].get(pos.getX()&15,pos.getY()&15,pos.getZ()&15);
            }
            @Override public int getRawBrightness(BlockPos pos,int darkening){return Math.max(getBrightness(LightLayer.SKY,pos)-darkening,getBrightness(LightLayer.BLOCK,pos));}
        };
    }
}
