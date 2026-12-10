package prism.ultrafar;

import java.awt.image.BufferedImage;
import java.io.DataInputStream;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import javax.imageio.ImageIO;
import net.minecraft.client.Minecraft;
import net.minecraft.resources.Identifier;

/** A PFS1 saved-volume block palette, lossless vertical state runs and filtered material sprites. */
public final class SurfaceField {
    private static final int MAGIC=0x31534650, HEADER=20, STATE_WORDS=14, TILE_WORDS=341;
    private final int[] words;
    private final boolean allColumnsValid;

    private SurfaceField(int[] words,boolean allColumnsValid){
        this.words=words; this.allColumnsValid=allColumnsValid;
    }
    public long seed(){return (Integer.toUnsignedLong(words[3])<<32)|Integer.toUnsignedLong(words[2]);}
    public int x(){return words[4];}
    public int y(){return words[5];}
    public int z(){return words[6];}
    public int sizeX(){return words[7];}
    public int sizeY(){return words[8];}
    public int sizeZ(){return words[9];}
    public boolean allColumnsValid(){return allColumnsValid;}
    /** Little-endian uint table for an R32_UINT buffer. Treat the returned array as immutable. */
    public int[] words(){return words;}

    /** Add conservative [minY,maxY) bounds for each horizontal 8x8 group.
     * Header word 1 is the on-disk word count and locates this runtime-only suffix. */
    public int[] uploadWords(){
        int nx=sizeX(), nz=sizeZ(), gx=Math.ceilDiv(nx,8), gz=Math.ceilDiv(nz,8);
        int[] result=java.util.Arrays.copyOf(words,Math.addExact(words.length,Math.multiplyExact(gx,gz)));
        int bounds=words[12]+nx*nz+1;
        for(int z=0;z<nz;z++)for(int x=0;x<nx;x++){
            int r=words[bounds+x+nx*z], hi=(r>>>16)&32767;
            if(hi==0)continue;
            int i=words.length+(z/8)*gx+x/8, previous=result[i];
            int lo=r&65535;
            if(previous!=0){
                lo=Math.min(lo,previous&65535);hi=Math.max(hi,previous>>>16);
            }
            result[i]=(hi<<16)|lo;
        }
        return result;
    }

    public static SurfaceField load(Path path) throws IOException {
        long bytes=Files.size(path);
        if(bytes<4L*HEADER || bytes%4!=0 || bytes>Integer.MAX_VALUE)
            throw new IOException("invalid PFS1 file size: "+bytes);
        int[] words=new int[(int)(bytes/4)];
        try(var input=new DataInputStream(new java.io.BufferedInputStream(Files.newInputStream(path)))){
            for(int i=0;i<words.length;i++)words[i]=Integer.reverseBytes(input.readInt());
            if(input.read()!=-1)throw new IOException("PFS1 file changed during read");
        }
        return validate(words);
    }

    private static SurfaceField validate(int[] w) throws IOException {
        long columns=(long)w[7]*w[9];
        if(w[0]!=MAGIC || w[1]!=w.length || w[7]<=0 || w[8]<=0 || w[8]>32767 || w[9]<=0 ||
                columns>Integer.MAX_VALUE || w[10]<2 || w[10]>65536 || w[11]!=HEADER ||
                w[12]!=HEADER+(long)STATE_WORDS*w[10] || w[13]!=w[12]+3L*columns+1 ||
                w[19]<0 || w[14]!=w[13]+(long)w[19] || w[15]<=0 || w[15]>0xffffff ||
                w[17]!=w[14]+(long)TILE_WORDS*w[15] || w[18]<=0 || w[1]!=w[17]+3L*w[18] ||
                w[16]<=0 || w[16]>=w[10])
            throw new IOException("invalid PFS1 table layout");
        if(w[HEADER]!=0 || w[HEADER+1]!=0)throw new IOException("PFS1 state 0 must be air");
        for(int s=0;s<w[10];s++){
            int at=w[11]+STATE_WORDS*s;
            float h=Float.intBitsToFloat(w[at+1]);
            if(!(h>=0 && h<=1) || (w[at]&~15)!=0)throw new IOException("invalid PFS1 state geometry");
            for(int i=at+2;i<at+STATE_WORDS;i++)
                if((w[i]&0xffffff)>=w[15] || (w[i]>>>24)>6)throw new IOException("invalid PFS1 material");
        }
        int count=(int)columns, first=w[12], bound=first+count+1, tint=bound+count;
        if(w[first]!=0 || w[first+count]!=w[19])throw new IOException("invalid PFS1 directory");
        boolean complete=true;
        for(int c=0;c<count;c++){
            int a=w[first+c], b=w[first+c+1], range=w[bound+c];
            int lo=range&65535, hi=(range>>>16)&32767;
            if(range>=0)complete=false;
            if(a<0 || b<a || b>w[19] || hi>w[8] || lo>hi || w[tint+c]<0 || w[tint+c]>=w[18] ||
                    ((lo==hi)!=(a==b)) || (range>=0 && (range!=0 || b!=a)))
                throw new IOException("invalid PFS1 column");
            int start=lo;
            for(int i=a;i<b;i++){
                int run=w[w[13]+i], end=run>>>16, state=run&65535;
                if(end<=start || end>hi || state>=w[10])throw new IOException("invalid PFS1 state interval");
                start=end;
            }
            if(start!=hi)throw new IOException("incomplete PFS1 column");
        }
        return new SurfaceField(w,complete);
    }

    /** Make the coarse density surface use stone from the installed resource pack.
     * The volume consists of one invalid column and therefore never masks captured terrain. */
    public static SurfaceField fallback(Minecraft mc) throws IOException {
        var id=Identifier.withDefaultNamespace("textures/block/stone.png");
        BufferedImage stone;
        try(var in=mc.getResourceManager().getResourceOrThrow(id).open()){stone=ImageIO.read(in);}
        if(stone==null || stone.getHeight()<stone.getWidth())throw new IOException("invalid stone sprite "+id);
        int column=HEADER+2*STATE_WORDS, runs=column+4, tiles=runs, colors=tiles+2*TILE_WORDS;
        int[] w=new int[colors+3];
        int[] header={MAGIC,w.length,0,0,0,0,0,1,1,1,2,HEADER,column,runs,tiles,2,1,colors,1,0};
        System.arraycopy(header,0,w,0,HEADER);
        int state=HEADER+STATE_WORDS;
        w[state+1]=Float.floatToRawIntBits(1);
        for(int face=0;face<6;face++)w[state+2+2*face]=1;
        w[colors]=0x7fb24d;w[colors+1]=0x59ae30;w[colors+2]=0x3f76e4;
        bakeStone(stone,w,tiles+TILE_WORDS);
        return validate(w);
    }

    private static double linear(double x){return x<=.04045?x/12.92:Math.pow((x+.055)/1.055,2.4);}
    private static int srgb(double x){
        return (int)Math.round(255*Math.clamp(x<=.0031308?12.92*x:1.055*Math.pow(x,1/2.4)-.055,0,1));
    }
    private static void bakeStone(BufferedImage image,int[] words,int offset){
        // Filter in premultiplied linear RGB. Keep only the first frame of animated resource-pack sprites.
        int width=image.getWidth();
        for(int level=16;level>=1;level/=2){
            for(int y=0;y<level;y++)for(int x=0;x<level;x++){
                double red=0,green=0,blue=0,alpha=0,samples=0;
                int x0=x*width/level, y0=y*width/level;
                int x1=Math.max(x0+1,(x+1)*width/level), y1=Math.max(y0+1,(y+1)*width/level);
                for(int v=y0;v<y1;v++)for(int u=x0;u<x1;u++){
                    int argb=image.getRGB(u,v);
                    double a=(argb>>>24)/255.;
                    alpha+=a;samples++;
                    red+=a*linear(((argb>>>16)&255)/255.);
                    green+=a*linear(((argb>>>8)&255)/255.);
                    blue+=a*linear((argb&255)/255.);
                }
                int packed=0;
                if(alpha>0)packed=srgb(red/alpha)|(srgb(green/alpha)<<8)|(srgb(blue/alpha)<<16)|
                        ((int)Math.round(255*alpha/samples)<<24);
                words[offset++]=packed;
            }
        }
    }
}
