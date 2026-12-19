package prism.fartest;

import java.io.IOException;
import java.lang.reflect.Proxy;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Arrays;
import java.util.List;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Direction;
import net.minecraft.util.RandomSource;
import net.minecraft.world.level.BlockGetter;
import net.minecraft.world.level.ChunkPos;
import net.minecraft.world.level.WorldGenLevel;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.levelgen.structure.BoundingBox;
import net.minecraft.world.level.levelgen.structure.StructurePiece;
import net.minecraft.world.level.levelgen.structure.structures.OceanMonumentPieces;

/** Compile the seed-independent monument exterior in local coordinates.
 * The GPU decides placement, orientation, fluid replacement and pillar depth.
 * The box excludes every child piece, so random interior rooms cannot leak
 * from the construction of the parent into the template. */
final class RegionMonuments {
    private static final int WIDTH = 68, HEIGHT = 27;
    private static final BoundingBox OUTSIDE = new BoundingBox(0, 300, 0, 15, 310, 15);
    private final byte[] cells = new byte[WIDTH * WIDTH * HEIGHT];
    private final List<BlockState> states;

    private RegionMonuments(List<BlockState> states) {
        this.states = states;
        Arrays.fill(cells, (byte) 255);
    }

    private int index(int x, int y, int z) {
        if (x < -5 || z < -5 || x > 62 || z > 62 || y < -1 || y > 25) throw new IndexOutOfBoundsException(x + " " + y + " " + z);
        return ((z + 5) * WIDTH + x + 5) * HEIGHT + y + 1;
    }

    private void put(BlockState state, int x, int y, int z) {
        int id = states.indexOf(state);
        if (id < 0 || id >= 255) throw new IllegalArgumentException("Unmapped monument material " + state);
        cells[index(x, y, z)] = (byte) id;
    }

    private BlockState get(int x, int y, int z) {
        int id = cells[index(x, y, z)] & 255;
        return id == 255 ? Blocks.AIR.defaultBlockState() : states.get(id);
    }

    private final class Shell extends OceanMonumentPieces.MonumentBuilding {
        Shell() { super(RandomSource.create(0), 0, 0, Direction.SOUTH); }

        @Override protected boolean chunkIntersects(BoundingBox box, int x0, int z0, int x1, int z1) { return true; }
        @Override protected void placeBlock(WorldGenLevel world, BlockState state, int x, int y, int z, BoundingBox box) { put(state, x, y, z); }
        @Override protected BlockState getBlock(BlockGetter world, int x, int y, int z, BoundingBox box) { return get(x, y, z); }
        @Override protected void fillColumnDown(WorldGenLevel world, BlockState state, int x, int y, int z, BoundingBox box) { put(state, x, y, z); }
    }

    private final class Penthouse extends OceanMonumentPieces.OceanMonumentPenthouse {
        Penthouse() { super(Direction.SOUTH, new BoundingBox(22, 52, 22, 35, 56, 35)); }

        @Override protected void placeBlock(WorldGenLevel world, BlockState state, int x, int y, int z, BoundingBox box) { put(state, x + 22, y + 13, z + 22); }
        @Override protected BlockState getBlock(BlockGetter world, int x, int y, int z, BoundingBox box) { return get(x + 22, y + 13, z + 22); }
        @Override protected void spawnElder(WorldGenLevel world, BoundingBox box, int x, int y, int z) {}
    }

    static void write(Path root, List<BlockState> states) throws IOException {
        var output = new RegionMonuments(states);
        var level = (WorldGenLevel) Proxy.newProxyInstance(WorldGenLevel.class.getClassLoader(), new Class<?>[]{WorldGenLevel.class}, (proxy, method, args) -> {
            if (method.getName().equals("getSeaLevel")) return 63;
            throw new UnsupportedOperationException(method.toString());
        });
        for (var piece : List.<StructurePiece>of(output.new Shell(), output.new Penthouse())) {
            piece.postProcess(level, null, null, RandomSource.create(0), OUTSIDE, new ChunkPos(0, 0), BlockPos.ZERO);
        }
        Files.write(root.resolve("monument-shell.bin"), output.cells);
    }
}
