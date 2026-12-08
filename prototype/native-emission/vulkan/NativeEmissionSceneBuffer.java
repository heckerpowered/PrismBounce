package prism.nativeemission;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.IntBuffer;
import java.util.Objects;

/** Packs shader-visible words into the existing Vulkan scene SSBO, without another binding.
 * Native geometry is section data, not an installed game save. Input blobs stay caller-owned.
 */
public final class NativeEmissionSceneBuffer {
    private static final int PBM1=0x314d4250, MTL1=0x314c544d, PBE1=0x31454250;
    private final int[] words;
    private NativeEmissionSceneBuffer(int[] words) { this.words=words; }
    public IntBuffer words() { return IntBuffer.wrap(words).asReadOnlyBuffer(); }
    public int emissionWordOffset() { return 2+words[0]+words[1]; }
    public int trailerWordOffset() {
        int e=emissionWordOffset();
        return e+words[e+4]+4*words[e+5];
    }

    /** Put words() into the mappable staging memory, then flush or submit as with the
     * existing scene SSBO. Geometry/material IDs must come from the same capture.
     */
    public static NativeEmissionSceneBuffer pack(byte[] mesh, byte[] materials, byte[] emission, int[] trailer) {
        var m=words(mesh,PBM1,4);
        var t=words(materials,MTL1,4);
        var e=words(emission,PBE1,8);
        Objects.requireNonNull(trailer,"trailer");
        int nodes=m.get(1),tris=m.get(2),mtls=m.get(3),colorStart=e.get(4),colors=e.get(5),emitters=e.get(3);
        if(nodes<0||tris<0||mtls<0||colors<0||emitters<0
            ||m.remaining()!=4L+10L*nodes+16L*tris
            ||t.get(1)!=mtls||t.get(2)!=4L+8L*mtls||t.get(3)<0||t.remaining()!=t.get(2)+(long)t.get(3)
            ||e.get(1)!=mtls||e.get(2)!=tris||emitters>tris
            ||colorStart!=8L+4L*mtls+4L*emitters+tris||e.remaining()!=colorStart+4L*colors
            ||e.get(6)!=0||e.get(7)!=0){
            throw new IllegalArgumentException("Inconsistent PBM1/MTL1/PBE1 capture or offsets");
        }
        int[] out=new int[Math.toIntExact(2L+m.remaining()+t.remaining()+e.remaining()+trailer.length)];
        out[0]=m.remaining(); out[1]=t.remaining();
        int tAt=2+out[0], eAt=tAt+out[1], end=eAt+e.remaining();
        m.get(out,2,out[0]); t.get(out,tAt,out[1]); e.get(out,eAt,end-eAt);
        System.arraycopy(trailer,0,out,end,trailer.length);
        return new NativeEmissionSceneBuffer(out);
    }

    private static IntBuffer words(byte[] bytes,int magic,int headerWords){
        Objects.requireNonNull(bytes,"blob");
        if((bytes.length&3)!=0||bytes.length<4*headerWords)
            throw new IllegalArgumentException("Invalid word alignment or truncated header");
        var words=ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN).asIntBuffer();
        if(words.get(0)!=magic)throw new IllegalArgumentException("Unexpected blob magic");
        return words;
    }
}
