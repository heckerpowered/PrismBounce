package prism.nativeemission;
import java.nio.*;
public final class NativeEmissionSceneBufferTest {
    private static byte[] words(int... w){
        ByteBuffer b=ByteBuffer.allocate(w.length*4).order(ByteOrder.LITTLE_ENDIAN);
        b.asIntBuffer().put(w);return b.array();
    }
    public static void main(String[] args){
        byte[] mesh=words(0x314d4250,0,0,0),mtl=words(0x314c544d,0,4,0),
               emission=words(0x31454250,0,0,0,8,0,0,0);
        var data=NativeEmissionSceneBuffer.pack(mesh,mtl,emission,new int[]{1,2,3});
        if(data.emissionWordOffset()!=10||data.trailerWordOffset()!=18||data.words().get(20)!=3)
            throw new AssertionError("Empty headers + cloud trailer offset");
        boolean threw=false;
        try{NativeEmissionSceneBuffer.pack(mesh,mtl,words(0x31454250,0,0,0,7,0,0,0),new int[0]);}
        catch(IllegalArgumentException expected){threw=true;}
        if(!threw)throw new AssertionError("Mismatched color table accepted");
        byte[] m2=new byte[4*(4+16)];
        ByteBuffer.wrap(m2).order(ByteOrder.LITTLE_ENDIAN).asIntBuffer().put(new int[]{0x314d4250,0,1,1});
        byte[] t2=words(0x314c544d,1,12,1,1,1,0,0,0xffffffff,0,0,0,0xffffffff);
        byte[] e2=words(0x31454250,1,1,1,17,1,0,0,1,1,0,1,0,0x3f800000,0x3f000000,0,0x3f000000,0x40000000,0,0,0);
        var full=NativeEmissionSceneBuffer.pack(m2,t2,e2,new int[]{0xabcd});
        if(full.emissionWordOffset()!=35||full.trailerWordOffset()!=56||full.words().get(56)!=0xabcd)
            throw new AssertionError("Populated headers + trailer offset");
        e2[0]=0;
        if(full.words().get(35)!=0x31454250||!full.words().isReadOnly())
            throw new AssertionError("Result must never alias input, or expose mutable contents");
        System.out.println("4 NativeEmissionSceneBuffer checks passed");
    }
}
