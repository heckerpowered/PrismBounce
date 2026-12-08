package prism.primary;
import java.nio.*;
import java.util.*;

final class EditReplay {
    static final boolean ENABLED=RayVariants.edit();
    static final boolean VIEW=RayVariants.editView();
    static final int FRAME=27; // zero-based, same frame as an observed membership update
    private final int sectionX,sectionY,sectionZ;
    final int[] prim;
    private final BitSet removed;
    private EditReplay(int x,int y,int z,int[] prim){
        this.sectionX=x;this.sectionY=y;this.sectionZ=z;this.prim=prim;
        this.removed=new BitSet();
        for(int p:prim)removed.set(p);
    }
    static EditReplay read(int triangleCount,byte[] contents){
        if(!ENABLED)return null;
        if(contents==null)throw new IllegalStateException("Missing verified replay edit sidecar");
        var data=ByteBuffer.wrap(contents).order(ByteOrder.LITTLE_ENDIAN);
        if(data.remaining()<24||data.getInt()!=0x31444550||data.getInt()!=triangleCount)
            throw new IllegalArgumentException("Edit sidecar does not match native mesh");
        int x=data.getInt(),y=data.getInt(),z=data.getInt(),count=data.getInt();
        if(count<1||count>64||data.remaining()!=4*count)throw new IllegalArgumentException("Unsupported deletion count");
        int[] prim=new int[count];
        for(int i=0;i<count;i++){
            prim[i]=data.getInt();
            if(prim[i]<0||prim[i]>=triangleCount||i>0&&prim[i]<=prim[i-1])
                throw new IllegalArgumentException("Noncanonical deletion IDs");
        }
        return new EditReplay(x,y,z,prim);
    }
    boolean belongs(int x,int y,int z){return x==sectionX&&y==sectionY&&z==sectionZ;}
    boolean removed(int primitive){return removed.get(primitive);}
}
