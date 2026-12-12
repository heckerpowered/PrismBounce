package prism.primary;

import java.io.*;
import java.nio.file.*;
import java.util.Arrays;

/** One static XZ tile of the default 26.3 Overworld. Heights are absolute block Y. */
record TerrainField(long seed, int x, int z, int pitch, int cells, int maskOffset, int[] words) {
    public static TerrainField load(Path file) throws IOException {
        try (var in = new DataInputStream(new BufferedInputStream(Files.newInputStream(file)))) {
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

    /** Finest first. Each successive tile owns only the ring outside its predecessor. */
    static int[] append(int[] scene, String paths, Long seed, double ox, double oy, double oz) throws IOException {
        if (paths == null) return scene;
        if (seed == null) throw new IOException("Far terrain needs an Overworld seed");
        String[] files = paths.split(",", -1);
        var levels = new TerrainField[files.length];
        int length = Math.addExact(scene.length, 1 + levels.length);
        for (int i = 0; i < files.length; i++) {
            var tile = load(Path.of(files[i].strip()));
            if (tile.seed != seed.longValue()) throw new IOException("PFT1 seed mismatch");
            if (i == 0 && files.length > 1 && scene[3] > 0 &&
                (tile.x - ox > Float.intBitsToFloat(scene[6]) || tile.z - oz > Float.intBitsToFloat(scene[8]) ||
                 tile.x + tile.span() - ox < Float.intBitsToFloat(scene[9]) ||
                 tile.z + tile.span() - oz < Float.intBitsToFloat(scene[11])))
                throw new IOException("The finest nested field must enclose the native footprint");
            if (i > 0) {
                var inner = levels[i-1];
                if (tile.pitch <= inner.pitch || tile.x > inner.x || tile.z > inner.z ||
                    tile.x + tile.span() < inner.x + inner.span() || tile.z + tile.span() < inner.z + inner.span())
                    throw new IOException("Far terrain levels must be nested with increasing pitch");
            }
            levels[i] = tile;
            length = Math.addExact(length, 6 + tile.words.length);
        }
        int[] result = Arrays.copyOf(scene, length);
        int base = scene.length, at = base + 1 + levels.length;
        result[base] = levels.length;
        for (int i = 0; i < levels.length; i++) {
            var tile = levels[i];
            result[base + 1 + i] = at;
            result[at++] = Float.floatToRawIntBits((float)(tile.x - ox));
            result[at++] = Float.floatToRawIntBits((float)-oy);
            result[at++] = Float.floatToRawIntBits((float)(tile.z - oz));
            result[at++] = tile.cells;
            result[at++] = tile.pitch;
            result[at++] = tile.maskOffset;
            System.arraycopy(tile.words, 0, result, at, tile.words.length);
            at += tile.words.length;
        }
        return result;
    }

    private int span() { return cells * pitch; }
}
