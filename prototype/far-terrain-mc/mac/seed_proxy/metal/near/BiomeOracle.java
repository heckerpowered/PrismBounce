import java.io.*;
import java.nio.file.*;
import net.minecraft.world.level.biome.BiomeManager;

final class BiomeOracle {
    public static void main(String[] args) throws Exception {
        int[] at = new int[3];
        var sampler = new BiomeManager((x,y,z) -> { at[0]=x;at[1]=y;at[2]=z;return null; }, BiomeManager.obfuscateSeed(Long.parseLong(args[0])));
        try (var in = new DataInputStream(new BufferedInputStream(Files.newInputStream(Path.of(args[1]))));var out = new DataOutputStream(new BufferedOutputStream(Files.newOutputStream(Path.of(args[2]))))) {
            int count = Math.toIntExact(Files.size(Path.of(args[1])) / 16);
            for (int i=0;i<count;i++) {
                int x=Integer.reverseBytes(in.readInt()),y=Integer.reverseBytes(in.readInt()),z=Integer.reverseBytes(in.readInt());in.readInt();
                sampler.getBiome(x,y,z);
                for (int coord:at) out.writeInt(Integer.reverseBytes(coord));
            }
        }
    }
}
