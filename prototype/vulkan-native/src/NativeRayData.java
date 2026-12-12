package prism.primary;

import java.io.IOException;
import java.nio.*;
import java.nio.file.*;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.HexFormat;
import java.util.Locale;
import java.util.Properties;

/** Scene metadata is optional for old software-only scene archives, required for hardware auto. */
public final class NativeRayData {
    public enum Mode { Auto, Software, RequireHardware }
    public static Mode mode(){
        return switch(System.getProperty("prism.native.rays","auto").toLowerCase(Locale.ROOT)){
            case "auto" -> Mode.Auto;
            case "software" -> Mode.Software;
            case "hardware" -> Mode.RequireHardware;
            default -> throw new IllegalArgumentException("prism.native.rays must be auto, software or hardware");
        };
    }

    private final byte[] opacity;
    private final IntBuffer owners,contacts,ranks;
    private NativeRayData(IntBuffer owners,IntBuffer contacts,IntBuffer ranks,byte[] opacity){
        this.opacity=opacity;
        this.owners=owners;this.contacts=contacts;this.ranks=ranks;
    }
    static NativeRayData read(Path dir,byte[] mesh,byte[] materials) throws IOException{
        var manifest=new Properties();
        var names=dir.resolve("ray-layout.properties");
        if(!Files.isRegularFile(names))return null;
        try(var in=Files.newBufferedReader(names)){manifest.load(in);}
        if(!"1".equals(manifest.getProperty("format")))throw new IllegalArgumentException("Unsupported ray metadata format");
        verify(manifest,"geometry.pbm",mesh);
        verify(manifest,"materials.mtl",materials);
        var owners=words(read(dir,manifest,"sections.pbs"));
        var contacts=words(read(dir,manifest,"contacts.pbc"));
        var ranks=words(read(dir,manifest,"draw-ranks.pbr"));
        var geometry=words(mesh);
        if(geometry.remaining()<4 || geometry.get(0)!=0x314d4250)throw new IllegalArgumentException("PBM1");
        int count=geometry.get(2);
        validateOwners(owners,count); validateContacts(contacts,count);
        if(ranks.remaining()!=2L+count||ranks.get(0)!=0x31524250||ranks.get(1)!=count)
            throw new IllegalArgumentException("Draw rank table does not match PBM1");
        var seen=new java.util.BitSet(count);
        for(int i=0;i<count;i++){
            int rank=ranks.get(i+2);
            if(rank<0||rank>=count||seen.get(rank))throw new IllegalArgumentException("Invalid draw rank");
            seen.set(rank);
        }
        byte[] opacity=null;
        if(RayVariants.opacity()){
            try{
                byte[] candidate=read(dir,manifest,"native-opacity.bin");
                // A level-one map is a single byte. Only the header and index
                // array are word-aligned, the payload need not end on a word.
                var header=ByteBuffer.wrap(candidate).order(ByteOrder.LITTLE_ENDIAN);
                if(header.remaining()<16 || header.getInt(4)!=count || header.getInt(0)!=0x324f4250)
                    throw new IllegalArgumentException("Need PBO2 baked for fractional coverage");
                int level=header.getInt(8),maps=header.getInt(12);
                if(level<1||level>8||maps<0||maps>count ||
                        16L+4L*count+((1L<<(2*level))/4L)*maps!=candidate.length)
                    throw new IllegalArgumentException("Bad PBO2 level, count or length");
                for(int i=0;i<count;i++){
                    int index=header.getInt(16+i*4);
                    if(index < -4 || index>=maps)throw new IllegalArgumentException("Invalid micromap index");
                }
                if(maps>0)opacity=candidate;
                else System.out.println("PRISM_OMM_DISABLED reason=no mixed microtriangles");
            }catch(IOException | IllegalArgumentException e){
                System.out.printf("PRISM_OMM_DISABLED reason=%s%n",e.getMessage());
            }
        }
        return new NativeRayData(owners.slice(2,count*3).asReadOnlyBuffer(),contacts.asReadOnlyBuffer(),ranks.asReadOnlyBuffer(),opacity);
    }
    private static void validateOwners(IntBuffer owners,int count){
        if(count<=0||owners.remaining()!=2L+3L*count || owners.get(0)!=0x31534250 || owners.get(1)!=count)
            throw new IllegalArgumentException("Section ownership does not match PBM1");
    }
    private static void validateContacts(IntBuffer contacts,int count){
        if(contacts.remaining()<5L+count || contacts.get(0)!=0x31434250 || contacts.get(1)!=count)
            throw new IllegalArgumentException("Coplanar contact graph does not match PBM1");
        int links=contacts.get(2);
        if(links<0||contacts.remaining()!=5L+count+links||contacts.get(4)!=0||contacts.get(4+count)!=links)
            throw new IllegalArgumentException("Invalid contact graph layout");
        for(int i=0;i<count;i++){
            int first=contacts.get(4+i),end=contacts.get(5+i);
            if(first<0||end<first||end>links||end-first>64)throw new IllegalArgumentException("Invalid contact adjacency count");
            for(int k=first;k<end;k++){
                int peer=contacts.get(5+count+k);
                if(peer<0||peer>=count||peer==i)throw new IllegalArgumentException("Invalid contact peer");
            }
        }
    }
    byte[] opacity(){return opacity;}
    NativeRayData withoutOpacity(){return new NativeRayData(owners,contacts,ranks,null);}
    IntBuffer owners(){return owners.asReadOnlyBuffer();}
    int[] addContacts(int[] base){
        var a=java.util.Arrays.copyOf(base,Math.addExact(base.length,Math.addExact(contacts.remaining(),ranks.remaining())));
        contacts.duplicate().get(a,base.length,contacts.remaining());
        ranks.duplicate().get(a,base.length+contacts.remaining(),ranks.remaining());
        return a;
    }
    private static byte[] read(Path dir,Properties manifest,String name) throws IOException{
        byte[] b=Files.readAllBytes(dir.resolve(name));verify(manifest,name,b);return b;
    }
    private static void verify(Properties manifest,String name,byte[] bytes){
        var expected=manifest.getProperty("sha256."+name);
        try{
            var actual=HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(bytes));
            if(expected==null||!actual.equalsIgnoreCase(expected.trim()))
                throw new IllegalArgumentException(name+" does not match ray-layout.properties");
        }catch(NoSuchAlgorithmException impossible){throw new AssertionError(impossible);}
    }
    private static IntBuffer words(byte[] bytes){
        if((bytes.length&3)!=0)throw new IllegalArgumentException("Unaligned ray layout data");
        return ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN).asIntBuffer();
    }
}
