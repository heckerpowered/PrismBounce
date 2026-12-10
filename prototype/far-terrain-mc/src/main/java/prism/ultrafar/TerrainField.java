package prism.ultrafar;

import java.io.*;
import java.nio.*;
import java.nio.file.*;
import java.util.Objects;

/** One static XZ tile of the default 26.3 Overworld. Heights are absolute block Y. */
public record TerrainField(long seed, int x, int z, int pitch, int cells, int maskOffset, int[] words) {
    public static TerrainField load(Path file) throws IOException {
        try (var stream = file == null
                ? Objects.requireNonNull(TerrainField.class.getResourceAsStream("/prism-demo.pft"), "missing demo tile")
                : Files.newInputStream(file); var in = new DataInputStream(new BufferedInputStream(stream))) {
            if (in.readInt() != 0x50465431) throw new IOException("expected a PFT1 terrain file");
            long seed = Long.reverseBytes(in.readLong());
            int x = read(in), z = read(in), pitch = read(in), cells = read(in), minY = read(in), height = read(in);
            if (pitch <= 0 || pitch > 4096 || (pitch & (pitch-1)) != 0 || cells < 1 || cells > 1024 ||
                    (cells & (cells-1)) != 0 || x % pitch != 0 || z % pitch != 0 || minY != -64 || height != 384 ||
                    x < -30_000_000 || z < -30_000_000 || (long)x+pitch*cells > 30_000_000 || (long)z+pitch*cells > 30_000_000)
                throw new IOException("unsupported PFT1 tile dimensions or alignment");
            int leaf = (cells*cells-1)/3, offset = leaf + cells*cells;
            int[] words = new int[offset + 12*cells*cells];
            for (int c=0; c<cells*cells; ++c) {
                int lo=384, hi=0;
                for (int w=0; w<12; ++w) {
                    int bits=read(in);
                    words[offset+c*12+w]=bits;
                    if (bits!=0) {
                        lo=Math.min(lo,32*w+Integer.numberOfTrailingZeros(bits));
                        hi=32*(w+1)-Integer.numberOfLeadingZeros(bits);
                    }
                }
                if (hi>0) words[leaf+c]=(hi<<16)|lo;
            }
            if (in.read()!=-1) throw new IOException("trailing bytes in PFT1 file");
            for (int width=cells/2; width>0; width/=2) {
                int base=(width*width-1)/3, childBase=base+width*width;
                for (int iz=0; iz<width; ++iz) for (int ix=0; ix<width; ++ix) {
                    int lo=384, hi=0;
                    for (int dz=0; dz<2; ++dz) for (int dx=0; dx<2; ++dx) {
                        int r=words[childBase+(2*iz+dz)*(2*width)+2*ix+dx];
                        if (r!=0) { lo=Math.min(lo,r&65535); hi=Math.max(hi,r>>>16); }
                    }
                    if (hi>0) words[base+iz*width+ix]=(hi<<16)|lo;
                }
            }
            return new TerrainField(seed,x,z,pitch,cells,offset,words);
        }
    }

    private static int read(DataInputStream in) throws IOException { return Integer.reverseBytes(in.readInt()); }
}
