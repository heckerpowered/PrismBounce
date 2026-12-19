package prism.primary;

import java.util.ArrayList;
import java.util.List;

/** Non-overlapping film tiles, each read with a centered convolution halo. */
record FogGlowTilePlan(int fft, int radius, List<Tile> tiles) {
    record Tile(int x,int y,int width,int height) {}

    static FogGlowTilePlan over(int width,int height,int fft,int radius){
        int span=fft-2*radius;
        if(width<=0||height<=0||span<=0||radius<0)throw new IllegalArgumentException("Invalid Fog Glow tile extent");
        int columns=1+(width-1)/span,rows=1+(height-1)/span;
        var tiles=new ArrayList<Tile>(Math.multiplyExact(columns,rows));
        for(int row=0;row<rows;row++)for(int column=0;column<columns;column++){
            int x=column*span,y=row*span;
            tiles.add(new Tile(x,y,Math.min(span,width-x),Math.min(span,height-y)));
        }
        return new FogGlowTilePlan(fft,radius,List.copyOf(tiles));
    }
}
