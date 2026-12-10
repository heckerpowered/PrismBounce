package prism.ultrafar;

import java.io.DataInputStream;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;

/** Ground and canopy samples of a saved-world landscape, with a separate material atlas. */
public final class SurfaceLandscape {
    private static final int MAGIC=0x314c4650, HEADER=20;
    private final int[] words;
    private final boolean complete;
    private SurfaceLandscape(int[] words,boolean complete){this.words=words;this.complete=complete;}
    public static SurfaceLandscape empty(){
        int[] header=new int[HEADER]; header[0]=MAGIC; header[1]=HEADER; header[8]=1;
        return new SurfaceLandscape(header,false);
    }
    public long seed(){return (Integer.toUnsignedLong(words[3])<<32)|Integer.toUnsignedLong(words[2]);}
    public int x(){return words[4];}
    public int z(){return words[5];}
    public int width(){return words[6];}
    public int depth(){return words[7];}
    public int pitch(){return words[8];}
    public int sizeX(){return words[9];}
    public int sizeZ(){return words[10];}
    public int[] words(){return words;}
    public boolean complete(){return complete;}

    /** Blend the outside sample centers into a validated distant grid before the first GPU upload. */
    void stitchEdgesTo(SurfaceLandscape distant){
        double blendWidth=Math.min(2.0*distant.pitch(),.25*Math.min(width(),depth()));
        for(int iz=0;iz<sizeZ();iz++){
            double localZ=(iz+.5)*pitch(),marginZ=Math.min(localZ,depth()-localZ);
            for(int ix=0;ix<sizeX();ix++){
                double localX=(ix+.5)*pitch();
                double margin=Math.min(marginZ,Math.min(localX,width()-localX));
                if(margin>=blendWidth)continue;
                int at=record(ix,iz);
                if((words[at+3]>>>30)!=3)continue;
                double t=margin/blendWidth,weight=1.-t*t*(3.-2.*t);
                double target=distant.groundAt(x()+localX,z()+localZ);
                int ground=(short)words[at],top=(short)(words[at]>>>16);
                int newGround=(int)Math.floor(ground+weight*(target-ground)+.5);
                int newTop=(int)Math.floor(top+weight*(target-top)+.5);
                words[at]=(newGround&65535)|(newTop<<16);
            }
        }
        rebuildHeightRanges();
    }

    private int record(int ix,int iz){return words[11]+4*(iz*sizeX()+ix);}

    // Work in stored 1/64-block units. The diagonal joins (1,0) to (0,1).
    private double groundAt(double worldX,double worldZ){
        double u=(worldX-x())/pitch()-.5,v=(worldZ-z())/pitch()-.5;
        int ix=(int)Math.floor(u),iz=(int)Math.floor(v);
        double fx=u-ix,fz=v-iz;
        int x0=Math.clamp(ix,0,sizeX()-1),x1=Math.clamp(ix+1,0,sizeX()-1);
        int z0=Math.clamp(iz,0,sizeZ()-1),z1=Math.clamp(iz+1,0,sizeZ()-1);
        int h10=(short)words[record(x1,z0)],h01=(short)words[record(x0,z1)];
        if(fx+fz<1.){
            int h00=(short)words[record(x0,z0)];
            return h00+fx*(h10-h00)+fz*(h01-h00);
        }
        int h11=(short)words[record(x1,z1)];
        return h11+(1.-fx)*(h01-h11)+(1.-fz)*(h10-h11);
    }

    private void rebuildHeightRanges(){
        int range=words[18]+3*words[19];
        for(int iz=0;iz<sizeZ();iz+=16)for(int ix=0;ix<sizeX();ix+=16){
            int low=Short.MAX_VALUE,high=Short.MIN_VALUE;
            // Sixteen triangle intervals require seventeen sample centers on each axis.
            for(int z=iz;z<Math.min(iz+17,sizeZ());z++)for(int x=ix;x<Math.min(ix+17,sizeX());x++){
                int at=record(x,z);
                if(words[at+3]>=0)continue;
                int ground=(short)words[at],top=(short)(words[at]>>>16);
                low=Math.min(low,Math.min(ground,top));
                high=Math.max(high,Math.max(ground,top));
            }
            words[range++]=(low&65535)|(high<<16);
        }
    }

    public static SurfaceLandscape load(Path path)throws IOException{
        long bytes=Files.size(path);
        if(bytes<4L*HEADER || bytes%4!=0 || bytes>Integer.MAX_VALUE)
            throw new IOException("invalid PFL1 file size: "+bytes);
        int[] w=new int[(int)(bytes/4)];
        try(var in=new DataInputStream(new java.io.BufferedInputStream(Files.newInputStream(path)))){
            for(int i=0;i<w.length;i++)w[i]=Integer.reverseBytes(in.readInt());
            if(in.read()!=-1)throw new IOException("PFL1 file changed during read");
        }
        if(w[0]!=MAGIC || w[1]!=w.length || (long)w[9]*w[10]>(w.length-HEADER)/4 || w[8]<=0 || (w[8]&(w[8]-1))!=0 || w[9]<1 || w[10]<1 ||
                (long)w[8]*w[9]!=w[6] || (long)w[8]*w[10]!=w[7] || w[13]<1 || w[13]>65536 ||
                w[15]<1 || w[15]>0xffffff || w[17]<1 || w[17]>65535 || w[12]!=HEADER ||
                w[14]!=w[12]+14L*w[13] || w[16]!=w[14]+341L*w[15] || w[11]!=w[16]+3L*w[17] ||
                w[18]!=w[11]+4L*w[9]*w[10] || w[19]<1 || w[19]>31 ||
                w[18]+3L*w[19]>w.length)throw new IOException("invalid PFL1 table layout");
        int nx=w[9],nz=w[10];
        long at=w[18]+3L*w[19]+((nx+15L)/16)*((nz+15L)/16);
        for(int level=0;level<w[19];level++){
            int dir=w[18]+level*3;
            if(w[dir]!=at || w[dir+1]!=nx || w[dir+2]!=nz)throw new IOException("invalid PFL1 mip directory");
            at+=4L*nx*nz;
            if(nx==1 && nz==1 && level+1!=w[19])throw new IOException("extra PFL1 mips");
            if(level+1==w[19] && (nx!=1 || nz!=1))throw new IOException("missing PFL1 mips");
            nx=(nx+1)/2;nz=(nz+1)/2;
        }
        if(at!=w.length)throw new IOException("invalid PFL1 mip size");
        boolean complete=true;
        for(int cell=w[11];cell<w[18];cell+=4){
            if(w[cell+3]>=0)complete=false;
            int states=w[cell+1], colors=w[cell+2];
            if((states&65535)>=w[13] || states>>>16>=w[13] || (colors&65535)>=w[17] || colors>>>16>=w[17])
                throw new IOException("invalid PFL1 cell palette reference");
        }
        for(int state=w[12];state<w[14];state+=14)for(int f=state+2;f<state+14;f++)
            if((w[f]&0xffffff)>=w[15] || (w[f]>>>24)>6)throw new IOException("invalid PFL1 sprite reference");
        return new SurfaceLandscape(w,complete);
    }
}
