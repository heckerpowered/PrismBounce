package prism.fartest;

import java.io.*;
import java.nio.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.client.Minecraft;
import net.minecraft.client.model.geom.builders.UVPair;
import net.minecraft.client.renderer.block.dispatch.BlockStateModelPart;
import net.minecraft.core.Direction;
import net.minecraft.util.RandomSource;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;

public final class TemplateProbe {
    static final int RECORD=25;
    static final Direction[] FACES=Direction.values();
    static List<BlockState> states(){
        var states=new ArrayList<BlockState>();
        states.add(Blocks.AIR.defaultBlockState());
        states.add(Blocks.SPRUCE_LOG.defaultBlockState());
        states.add(Blocks.SPRUCE_LEAVES.defaultBlockState());
        for(int layers=1;layers<=8;layers++)states.add(Blocks.SNOW.defaultBlockState().setValue(SnowLayerBlock.LAYERS,layers));
        return states;
    }
    static List<BlockStateModelPart> parts(Minecraft mc,BlockState state){
        var result=new ArrayList<BlockStateModelPart>();
        mc.getModelManager().getBlockStateModelSet().get(state).collectParts(RandomSource.create(0),result);
        return result;
    }
    static void write(Minecraft mc,Path root) throws IOException{
        var states=states();
        try(var out=new DataOutputStream(new BufferedOutputStream(Files.newOutputStream(root.resolve("models.be"))))){
            for(int id=1;id<states.size();id++)for(var part:parts(mc,states.get(id)))for(int side=-1;side<6;side++)
                for(var q:part.getQuads(side<0?null:FACES[side])){
                    out.writeInt(id);out.writeInt(side);out.writeInt(q.direction().ordinal());out.writeInt(q.materialInfo().layer().ordinal());out.writeInt(q.materialInfo().tintIndex());
                    for(int k=0;k<4;k++){var p=q.position(k);out.writeFloat(p.x());out.writeFloat(p.y());out.writeFloat(p.z());out.writeFloat(UVPair.unpackU(q.packedUV(k)));out.writeFloat(UVPair.unpackV(q.packedUV(k)));}
                }
        }
        try(var out=Files.newOutputStream(root.resolve("sides.bin"))){
            for(var s:states)for(var n:states)for(var f:FACES)out.write(Block.shouldRenderFace(s,n,f)?1:0);
        }
        // Reference local mesh. This occupancy comes from the unmodified Java
        // TreeFeature oracle. The independent Metal path starts from the seed.
        var source=ByteBuffer.wrap(Files.readAllBytes(root.resolve("grove-oracle/expected.bin"))).order(ByteOrder.BIG_ENDIAN);
        try(var out=new DataOutputStream(new BufferedOutputStream(Files.newOutputStream(root.resolve("geometry-ref.be"))))){
            for(int i=0;i<24;i++){
                int base=i*1316+20;
                byte[] blocks=new byte[1296];source.get(base,blocks,0,blocks.length);
                // Exercise eight prescribed snow states separately. This checks
                // block models, independent of the world's precipitation decision.
                for(int z=0;z<9;z++)for(int x=0;x<9;x++)for(int y=14;y>=0;y--)if(blocks[(y*9+z)*9+x]!=0){blocks[((y+1)*9+z)*9+x]=(byte)(3+i/3%8);break;}
                for(int j=0;j<blocks.length;j++){
                    int id=blocks[j]; if(id==0)continue;
                    int x=j%9,y=j/81,z=j/9%9;
                    var s=states.get(id);
                    for(var part:parts(mc,s))for(int side=-1;side<6;side++){
                        if(side>=0){
                            var f=FACES[side];int a=x+f.getStepX(),b=y+f.getStepY(),c=z+f.getStepZ();
                            int n=a>=0&&a<9&&b>=0&&b<16&&c>=0&&c<9?blocks[(b*9+c)*9+a]:0;
                            if(!Block.shouldRenderFace(s,states.get(n),f))continue;
                        }
                        for(var q:part.getQuads(side<0?null:FACES[side])){
                            out.writeInt(id);out.writeInt(side);out.writeInt(q.direction().ordinal());out.writeInt(q.materialInfo().layer().ordinal());out.writeInt(q.materialInfo().tintIndex());
                            for(int k=0;k<4;k++){var p=q.position(k);out.writeFloat(x+p.x());out.writeFloat(y+p.y());out.writeFloat(z+p.z());out.writeFloat(UVPair.unpackU(q.packedUV(k)));out.writeFloat(UVPair.unpackV(q.packedUV(k)));}
                        }
                    }
                }
            }
        }
    }
}
