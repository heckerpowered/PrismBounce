package prism.fartest;

import java.io.IOException;
import java.lang.reflect.Proxy;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import net.minecraft.commands.arguments.blocks.BlockStateParser;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Direction;
import net.minecraft.resources.ResourceKey;
import net.minecraft.util.RandomSource;
import net.minecraft.world.level.BlockGetter;
import net.minecraft.world.level.ChunkPos;
import net.minecraft.world.level.LevelAccessor;
import net.minecraft.world.level.WorldGenLevel;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.BlockStateProperties;
import net.minecraft.world.level.levelgen.LegacyRandomSource;
import net.minecraft.world.level.levelgen.structure.BoundingBox;
import net.minecraft.world.level.levelgen.structure.structures.JungleTemplePiece;
import net.minecraft.world.level.storage.loot.LootTable;

/** Exports the four orientations of the stock procedural jungle temple.
 * A cell retains its last selector draw, counting overwritten placements and
 * loot seeds. The GPU supplies elevation, biome, orientation and all draws. */
final class RegionTemples extends JungleTemplePiece {
    private record Cell(BlockState state, int draw) {}
    private static final class Sequence extends LegacyRandomSource {
        private final int orientation;
        private int calls;
        private int selector;

        Sequence(int orientation) { super(0); this.orientation = orientation; }

        @Override public int nextInt(int n) {
            if (n != 4) throw new IllegalStateException("Unexpected direction bound " + n);
            return orientation;
        }
        @Override public float nextFloat() {
            if (selector != 0) throw new IllegalStateException("Unconsumed stone selector");
            selector = ++calls;
            return 0;
        }
    }

    private final Sequence sequence;
    private final LinkedHashMap<BlockPos, Cell> cells = new LinkedHashMap<>();

    private RegionTemples(Sequence sequence) {
        super(sequence, 0, 0);
        this.sequence = sequence;
    }

    @Override protected boolean updateAverageGroundHeight(LevelAccessor level, BoundingBox box, int offset) { return true; }

    @Override protected void placeBlock(WorldGenLevel level, BlockState state, int x, int y, int z, BoundingBox box) {
        if (sequence.selector != 0 && !state.is(Blocks.COBBLESTONE)) throw new IllegalStateException("Unknown random material " + state);
        cells.put(getWorldPos(x, y, z).immutable(), new Cell(state.mirror(getMirror()).rotate(getRotation()), sequence.selector));
        sequence.selector = 0;
    }

    @Override protected boolean createDispenser(WorldGenLevel level, BoundingBox box, RandomSource random, int x, int y, int z, Direction facing, ResourceKey<LootTable> loot) {
        placeBlock(level, Blocks.DISPENSER.defaultBlockState().setValue(BlockStateProperties.FACING, facing), x, y, z, box);
        sequence.calls += 2;
        return true;
    }

    @Override protected boolean createChest(WorldGenLevel level, BoundingBox box, RandomSource random, int x, int y, int z, ResourceKey<LootTable> loot) {
        var view = (BlockGetter) Proxy.newProxyInstance(BlockGetter.class.getClassLoader(), new Class<?>[]{BlockGetter.class}, (proxy, method, args) -> {
            if (!method.getName().equals("getBlockState")) throw new UnsupportedOperationException(method.toString());
            var neighbor = cells.get(args[0]);
            return neighbor == null ? Blocks.AIR.defaultBlockState() : neighbor.state();
        });
        var pos = getWorldPos(x, y, z).immutable();
        cells.put(pos, new Cell(reorient(view, pos, Blocks.CHEST.defaultBlockState()), 0));
        sequence.calls += 2;
        return true;
    }

    static void write(Path root) throws IOException {
        Path templates = root.resolve("template-states.txt");
        var states = new LinkedHashSet<>(Files.readAllLines(templates));
        var lines = new ArrayList<String>();
        for (int orientation = 0; orientation < 4; orientation++) {
            var sequence = new Sequence(orientation);
            var piece = new RegionTemples(sequence);
            piece.postProcess(null, null, null, sequence, new BoundingBox(0, -64, 0, 15, 319, 15), new ChunkPos(0, 0), BlockPos.ZERO);
            if (sequence.selector != 0) throw new IllegalStateException("Incomplete selector trace");
            for (var entry : piece.cells.entrySet()) {
                var pos = entry.getKey();
                var cell = entry.getValue();
                String state = BlockStateParser.serialize(cell.state());
                states.add(state);
                lines.add(orientation + " " + pos.getX() + " " + (pos.getY() - 64) + " " + pos.getZ() + " " + cell.draw() + " " + state);
            }
        }
        Files.write(templates, states);
        Files.write(root.resolve("temple.txt"), lines);
    }
}
