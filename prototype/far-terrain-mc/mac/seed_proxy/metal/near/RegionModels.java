package prism.fartest;

import java.io.*;
import com.mojang.brigadier.exceptions.CommandSyntaxException;
import net.minecraft.commands.arguments.blocks.BlockStateParser;
import java.nio.file.Path;
import java.nio.file.Files;
import java.util.*;
import net.minecraft.client.Minecraft;
import net.minecraft.client.model.geom.builders.UVPair;
import net.minecraft.client.renderer.block.dispatch.BlockStateModelPart;
import net.minecraft.core.BlockPos;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.core.registries.Registries;
import net.minecraft.core.Direction;
import net.minecraft.tags.BlockTags;
import net.minecraft.tags.FluidTags;
import net.minecraft.util.RandomSource;
import net.minecraft.world.level.EmptyBlockGetter;
import net.minecraft.world.level.biome.FeatureSorter;
import net.minecraft.world.level.lighting.LightEngine;
import net.minecraft.world.phys.AABB;
import net.minecraft.world.phys.shapes.Shapes;
import net.minecraft.world.item.DyeColor;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.CreakingHeartState;
import net.minecraft.world.level.block.state.properties.WallSide;
import net.minecraft.world.level.block.state.properties.RailShape;
import net.minecraft.world.level.block.state.properties.SpeleothemThickness;
import net.minecraft.world.level.block.state.properties.BlockStateProperties;
import net.minecraft.world.level.block.state.properties.DoubleBlockHalf;

/** Resource pack only. No level or model data from the reference scene is queried. */
public final class RegionModels {
    static final Direction[] FACES = Direction.values();
    static List<BlockState> states() {
        var states = new ArrayList<BlockState>();
        for (Block block : new Block[]{Blocks.AIR, Blocks.SPRUCE_LOG, Blocks.SPRUCE_LEAVES, Blocks.SNOW, Blocks.SNOW_BLOCK, Blocks.POWDER_SNOW, Blocks.GRASS_BLOCK, Blocks.DIRT, Blocks.STONE, Blocks.PACKED_ICE, Blocks.ICE, Blocks.GRAVEL, Blocks.SAND, Blocks.OAK_LOG, Blocks.OAK_LEAVES, Blocks.BIRCH_LOG, Blocks.BIRCH_LEAVES, Blocks.DARK_OAK_LOG, Blocks.DARK_OAK_LEAVES, Blocks.SHORT_GRASS, Blocks.FERN, Blocks.BUSH, Blocks.TALL_GRASS, Blocks.LARGE_FERN, Blocks.PODZOL, Blocks.COARSE_DIRT, Blocks.WATER, Blocks.CHERRY_LOG, Blocks.CHERRY_LEAVES, Blocks.PALE_OAK_LOG, Blocks.PALE_OAK_LEAVES, Blocks.DANDELION, Blocks.POPPY, Blocks.AZURE_BLUET, Blocks.CORNFLOWER, Blocks.OXEYE_DAISY}) {
            states.add(block.defaultBlockState());
        }
        states.add(Blocks.TALL_GRASS.defaultBlockState().setValue(BlockStateProperties.DOUBLE_BLOCK_HALF, DoubleBlockHalf.UPPER));
        states.add(Blocks.LARGE_FERN.defaultBlockState().setValue(BlockStateProperties.DOUBLE_BLOCK_HALF, DoubleBlockHalf.UPPER));
        states.add(Blocks.GRASS_BLOCK.defaultBlockState().setValue(BlockStateProperties.SNOWY, true));
        states.add(Blocks.OAK_LOG.defaultBlockState().setValue(BlockStateProperties.AXIS, Direction.Axis.X));
        states.add(Blocks.OAK_LOG.defaultBlockState().setValue(BlockStateProperties.AXIS, Direction.Axis.Z));
        // Placement sees one kind of leaf litter. Its count and
        // horizontal facing live with the other sparse visual variants.
        for (var block : List.of(Blocks.LEAF_LITTER, Blocks.TUBE_CORAL_BLOCK, Blocks.TUBE_CORAL, Blocks.TUBE_CORAL_WALL_FAN, Blocks.SEA_PICKLE, Blocks.SPORE_BLOSSOM, Blocks.CAVE_VINES, Blocks.CAVE_VINES_PLANT, Blocks.AZALEA, Blocks.FLOWERING_AZALEA)) {
            states.add(block.defaultBlockState());
        }
        for (var block : List.of(Blocks.SMALL_DRIPLEAF, Blocks.BIG_DRIPLEAF, Blocks.BIG_DRIPLEAF_STEM)) {
            for (boolean wet : List.of(false, true)) states.add(block.defaultBlockState().setValue(BlockStateProperties.WATERLOGGED, wet));
        }
        states.add(Blocks.WILDFLOWERS.defaultBlockState());
        for (Block block : new Block[]{Blocks.LILAC, Blocks.ROSE_BUSH, Blocks.PEONY}) {
            states.add(block.defaultBlockState());
            states.add(block.defaultBlockState().setValue(BlockStateProperties.DOUBLE_BLOCK_HALF, DoubleBlockHalf.UPPER));
        }
        for (Block block : new Block[]{Blocks.LILY_OF_THE_VALLEY, Blocks.ALLIUM, Blocks.ORANGE_TULIP, Blocks.RED_TULIP, Blocks.PINK_TULIP, Blocks.WHITE_TULIP, Blocks.COAL_ORE, Blocks.IRON_ORE, Blocks.DIORITE, Blocks.GRANITE, Blocks.ANDESITE, Blocks.RED_MUSHROOM_BLOCK, Blocks.BROWN_MUSHROOM_BLOCK, Blocks.MUSHROOM_STEM, Blocks.RED_MUSHROOM, Blocks.BROWN_MUSHROOM, Blocks.PUMPKIN, Blocks.ACACIA_LOG, Blocks.ACACIA_LEAVES}) {
            var state = block.defaultBlockState();
            if (block == Blocks.MUSHROOM_STEM) state = state.setValue(HugeMushroomBlock.UP, false).setValue(HugeMushroomBlock.DOWN, false);
            states.add(state);
        }
        for (Block block : new Block[]{Blocks.BIRCH_LOG, Blocks.SPRUCE_LOG}) {
            states.add(block.defaultBlockState().setValue(BlockStateProperties.AXIS, Direction.Axis.X));
            states.add(block.defaultBlockState().setValue(BlockStateProperties.AXIS, Direction.Axis.Z));
        }
        states.add(Blocks.BEE_NEST.defaultBlockState().setValue(BlockStateProperties.HORIZONTAL_FACING, Direction.SOUTH));
        for (var side : List.of(BlockStateProperties.EAST, BlockStateProperties.WEST, BlockStateProperties.SOUTH, BlockStateProperties.NORTH)) {
            states.add(Blocks.VINE.defaultBlockState().setValue(side, true));
        }
        states.add(Blocks.PINK_PETALS.defaultBlockState());
        for (Block block : new Block[]{Blocks.CHERRY_LOG, Blocks.ACACIA_LOG}) {
            states.add(block.defaultBlockState().setValue(BlockStateProperties.AXIS, Direction.Axis.X));
            states.add(block.defaultBlockState().setValue(BlockStateProperties.AXIS, Direction.Axis.Z));
        }
        // Dark-oak trunk placers use upright logs even along a bend.
        for (boolean tip : new boolean[]{false, true}) states.add(Blocks.PALE_HANGING_MOSS.defaultBlockState().setValue(HangingMossBlock.TIP, tip));
        for (Block block : new Block[]{Blocks.MOSSY_COBBLESTONE, Blocks.MOSS_BLOCK, Blocks.PALE_MOSS_BLOCK, Blocks.ROOTED_DIRT, Blocks.CLAY, Blocks.NETHERRACK, Blocks.OBSIDIAN, Blocks.CRYING_OBSIDIAN, Blocks.MAGMA_BLOCK, Blocks.GOLD_BLOCK, Blocks.CALCITE, Blocks.DRIPSTONE_BLOCK, Blocks.COPPER_ORE, Blocks.TUFF, Blocks.DEEPSLATE, Blocks.SANDSTONE, Blocks.EMERALD_ORE, Blocks.GOLD_ORE, Blocks.RED_SAND, Blocks.RED_SANDSTONE, Blocks.TERRACOTTA, Blocks.DYED_TERRACOTTA.pick(DyeColor.ORANGE), Blocks.DYED_TERRACOTTA.pick(DyeColor.WHITE), Blocks.DYED_TERRACOTTA.pick(DyeColor.YELLOW), Blocks.DYED_TERRACOTTA.pick(DyeColor.BROWN), Blocks.DYED_TERRACOTTA.pick(DyeColor.RED), Blocks.DYED_TERRACOTTA.pick(DyeColor.LIGHT_GRAY), Blocks.MYCELIUM, Blocks.MUD, Blocks.BLUE_ICE}) {
            states.add(block.defaultBlockState());
        }
        for (Block block : new Block[]{Blocks.SULFUR, Blocks.CINNABAR, Blocks.BEDROCK, Blocks.RAW_COPPER_BLOCK, Blocks.RAW_IRON_BLOCK, Blocks.DEEPSLATE_IRON_ORE, Blocks.DIAMOND_ORE, Blocks.DEEPSLATE_COPPER_ORE, Blocks.INFESTED_STONE, Blocks.COBBLESTONE, Blocks.STONE_BRICKS, Blocks.CRACKED_STONE_BRICKS, Blocks.MOSSY_STONE_BRICKS, Blocks.BLACKSTONE, Blocks.LAPIS_ORE, Blocks.REDSTONE_ORE}) states.add(block.defaultBlockState());
        for (var block : new Block[]{Blocks.STONE_BRICK_SLAB, Blocks.MOSSY_STONE_BRICK_SLAB, Blocks.SMOOTH_STONE_SLAB, Blocks.STONE_SLAB}) {
            for (var type : net.minecraft.world.level.block.state.properties.SlabType.values()) {
                states.add(block.defaultBlockState().setValue(BlockStateProperties.SLAB_TYPE, type));
            }
        }
        for (var block : new Block[]{Blocks.CHISELED_STONE_BRICKS, Blocks.STONE_BRICK_STAIRS, Blocks.STONE_BRICK_WALL, Blocks.IRON_BARS, Blocks.LAVA, Blocks.CHEST}) {
            states.add(block.defaultBlockState());
        }
        // Keep the compact physical palette independent from model variants.
        for (Block block : new Block[]{Blocks.KELP, Blocks.KELP_PLANT, Blocks.SEAGRASS, Blocks.TALL_SEAGRASS}) states.add(block.defaultBlockState());
        states.add(Blocks.TALL_SEAGRASS.defaultBlockState().setValue(BlockStateProperties.DOUBLE_BLOCK_HALF, DoubleBlockHalf.UPPER));
        for (var axis : List.of(Direction.Axis.Y, Direction.Axis.X, Direction.Axis.Z)) states.add(Blocks.JUNGLE_LOG.defaultBlockState().setValue(BlockStateProperties.AXIS, axis));
        states.add(Blocks.JUNGLE_LEAVES.defaultBlockState());
        for (var leaves : net.minecraft.world.level.block.state.properties.BambooLeaves.values()) {
            states.add(Blocks.BAMBOO.defaultBlockState().setValue(BambooStalkBlock.AGE, 1).setValue(BambooStalkBlock.LEAVES, leaves));
        }
        for (Block block : new Block[]{Blocks.PRISMARINE, Blocks.PRISMARINE_BRICKS, Blocks.DARK_PRISMARINE, Blocks.SEA_LANTERN, Blocks.WET_SPONGE, Blocks.OAK_PLANKS, Blocks.MELON, Blocks.SUGAR_CANE, Blocks.LILY_PAD, Blocks.FIREFLY_BUSH, Blocks.DEAD_BUSH}) states.add(block.defaultBlockState());
        states.add(Blocks.COCOA.defaultBlockState());
        states.add(Blocks.VINE.defaultBlockState().setValue(BlockStateProperties.UP, true));
        states.add(Blocks.SUNFLOWER.defaultBlockState().setValue(BlockStateProperties.DOUBLE_BLOCK_HALF, DoubleBlockHalf.LOWER));
        states.add(Blocks.SUNFLOWER.defaultBlockState().setValue(BlockStateProperties.DOUBLE_BLOCK_HALF, DoubleBlockHalf.UPPER));
        states.add(Blocks.SWEET_BERRY_BUSH.defaultBlockState().setValue(SweetBerryBushBlock.AGE, 3));
        for (Block block : new Block[]{Blocks.MANGROVE_LOG, Blocks.MANGROVE_LEAVES, Blocks.MANGROVE_ROOTS, Blocks.MUDDY_MANGROVE_ROOTS, Blocks.MOSS_CARPET}) states.add(block.defaultBlockState());
        states.add(Blocks.MANGROVE_ROOTS.defaultBlockState().setValue(BlockStateProperties.WATERLOGGED, true));
        for (int age = 0; age <= 4; age++) states.add(Blocks.MANGROVE_PROPAGULE.defaultBlockState().setValue(BlockStateProperties.HANGING, true).setValue(MangrovePropaguleBlock.AGE, age));
        states.add(Blocks.MANGROVE_LEAVES.defaultBlockState().setValue(BlockStateProperties.WATERLOGGED, true));
        states.add(Blocks.PALE_MOSS_CARPET.defaultBlockState());
        states.add(Blocks.CLOSED_EYEBLOSSOM.defaultBlockState());
        states.add(Blocks.CREAKING_HEART.defaultBlockState().setValue(CreakingHeartBlock.STATE, CreakingHeartState.DORMANT).setValue(CreakingHeartBlock.NATURAL, true));
        for (Block block : new Block[]{Blocks.AZALEA_LEAVES, Blocks.FLOWERING_AZALEA_LEAVES, Blocks.HANGING_ROOTS, Blocks.BLUE_ORCHID}) states.add(block.defaultBlockState());
        for (var axis : List.of(Direction.Axis.Y, Direction.Axis.X, Direction.Axis.Z)) states.add(Blocks.POPLAR_LOG.defaultBlockState().setValue(BlockStateProperties.AXIS, axis));
        for (Block block : new Block[]{Blocks.RED_POPLAR_LEAVES, Blocks.ORANGE_POPLAR_LEAVES, Blocks.YELLOW_POPLAR_LEAVES, Blocks.SHELF_MUSHROOM, Blocks.RED_SHRUB, Blocks.SHORT_DRY_GRASS, Blocks.TALL_DRY_GRASS}) states.add(block.defaultBlockState());
        for (var block : List.of(Blocks.DARK_OAK_PLANKS, Blocks.COBWEB, Blocks.IRON_CHAIN, Blocks.SPAWNER)) states.add(block.defaultBlockState());
        for (var shape : List.of(RailShape.NORTH_SOUTH, RailShape.EAST_WEST)) states.add(Blocks.RAIL.defaultBlockState().setValue(RailBlock.SHAPE, shape));
        // A torch's direction and a spike's thickness affect the mesh.
        // The fluid flag changes placement and needs a distinct byte.
        states.add(Blocks.WALL_TORCH.defaultBlockState());
        for (boolean wet : List.of(false, true)) states.add(Blocks.POINTED_DRIPSTONE.defaultBlockState().setValue(PointedDripstoneBlock.WATERLOGGED, wet));
        for (var fence : List.of(Blocks.OAK_FENCE, Blocks.DARK_OAK_FENCE)) {
            for (var side : List.of(FenceBlock.NORTH, FenceBlock.EAST, FenceBlock.SOUTH, FenceBlock.WEST)) states.add(fence.defaultBlockState().setValue(side, true));
        }
        for (var block : List.of(Blocks.SMOOTH_BASALT, Blocks.AMETHYST_BLOCK, Blocks.BUDDING_AMETHYST, Blocks.SMALL_AMETHYST_BUD, Blocks.CACTUS, Blocks.CACTUS_FLOWER)) states.add(block.defaultBlockState());
        // Mask 1 is also the physical state used by the sparse lichen store.
        if (states.size() >= 256) throw new IllegalStateException("Physical material palette exceeds one byte");
        for (int mask = 1; mask < 64; mask++) {
            var state = Blocks.GLOW_LICHEN.defaultBlockState();
            for (Direction face : FACES) state = state.setValue(MultifaceBlock.getFaceProperty(face), (mask & 1 << face.ordinal()) != 0);
            states.add(state);
        }
        for (int age = 0; age <= 2; age++) for (var side : List.of(Direction.NORTH, Direction.EAST, Direction.SOUTH, Direction.WEST)) {
            states.add(Blocks.COCOA.defaultBlockState().setValue(CocoaBlock.AGE, age).setValue(BlockStateProperties.HORIZONTAL_FACING, side));
        }
        // Horizontal bits are W,E,N,S. Only red caps can have a bare top.
        for (int index = 0; index < 48; index++) {
            var state = (index < 32 ? Blocks.RED_MUSHROOM_BLOCK : Blocks.BROWN_MUSHROOM_BLOCK).defaultBlockState();
            state = state.setValue(HugeMushroomBlock.DOWN, false).setValue(HugeMushroomBlock.UP, index >= 16);
            state = state.setValue(HugeMushroomBlock.WEST, (index & 1) != 0).setValue(HugeMushroomBlock.EAST, (index & 2) != 0);
            state = state.setValue(HugeMushroomBlock.NORTH, (index & 4) != 0).setValue(HugeMushroomBlock.SOUTH, (index & 8) != 0);
            states.add(state);
        }
        for (int n = 1; n <= 4; n++) for (Direction dir : new Direction[]{Direction.NORTH, Direction.EAST, Direction.SOUTH, Direction.WEST}) {
            states.add(Blocks.WILDFLOWERS.defaultBlockState().setValue(BlockStateProperties.HORIZONTAL_FACING, dir).setValue(BlockStateProperties.FLOWER_AMOUNT, n));
        }
        for (int n = 1; n <= 4; n++) for (Direction dir : new Direction[]{Direction.NORTH, Direction.EAST, Direction.SOUTH, Direction.WEST}) {
            states.add(Blocks.PINK_PETALS.defaultBlockState().setValue(BlockStateProperties.HORIZONTAL_FACING, dir).setValue(BlockStateProperties.FLOWER_AMOUNT, n));
        }
        for (int age = 0; age <= 1; age++) for (var side : List.of(Direction.NORTH, Direction.EAST, Direction.SOUTH, Direction.WEST)) {
            states.add(Blocks.SHELF_MUSHROOM.defaultBlockState().setValue(ShelfMushroomBlock.AGE, age).setValue(BlockStateProperties.HORIZONTAL_FACING, side));
        }
        // Lower carpet edges are NONE, LOW or TALL. A topper has no
        // horizontal base and at least one LOW edge. Both use N,E,S,W.
        for (int index = 0; index < 96; index++) {
            boolean base = index < 81;
            var state = Blocks.PALE_MOSS_CARPET.defaultBlockState().setValue(MossyCarpetBlock.BASE, base);
            int code = base ? index : index - 80;
            int radix = base ? 3 : 2;
            for (var property : List.of(MossyCarpetBlock.NORTH, MossyCarpetBlock.EAST, MossyCarpetBlock.SOUTH, MossyCarpetBlock.WEST)) {
                int edge = code % radix;
                state = state.setValue(property, edge == 0 ? WallSide.NONE : edge == 1 ? WallSide.LOW : WallSide.TALL);
                code /= radix;
            }
            states.add(state);
        }
        for (var block : List.of(Blocks.SMALL_AMETHYST_BUD, Blocks.MEDIUM_AMETHYST_BUD, Blocks.LARGE_AMETHYST_BUD, Blocks.AMETHYST_CLUSTER)) {
            for (boolean wet : List.of(false, true)) for (var face : FACES) {
                states.add(block.defaultBlockState().setValue(BlockStateProperties.FACING, face).setValue(BlockStateProperties.WATERLOGGED, wet));
            }
        }
        for (int n = 1; n <= 4; n++) for (Direction dir : new Direction[]{Direction.NORTH, Direction.EAST, Direction.SOUTH, Direction.WEST}) {
            states.add(Blocks.LEAF_LITTER.defaultBlockState().setValue(BlockStateProperties.HORIZONTAL_FACING, dir).setValue(BlockStateProperties.SEGMENT_AMOUNT, n));
        }
        var horizontal = List.of(Direction.NORTH, Direction.EAST, Direction.SOUTH, Direction.WEST);
        for (var block : List.of(Blocks.TUBE_CORAL_BLOCK, Blocks.BRAIN_CORAL_BLOCK, Blocks.BUBBLE_CORAL_BLOCK, Blocks.FIRE_CORAL_BLOCK, Blocks.HORN_CORAL_BLOCK)) states.add(block.defaultBlockState());
        for (var block : List.of(Blocks.TUBE_CORAL, Blocks.BRAIN_CORAL, Blocks.BUBBLE_CORAL, Blocks.FIRE_CORAL, Blocks.HORN_CORAL, Blocks.TUBE_CORAL_FAN, Blocks.BRAIN_CORAL_FAN, Blocks.BUBBLE_CORAL_FAN, Blocks.FIRE_CORAL_FAN, Blocks.HORN_CORAL_FAN)) states.add(block.defaultBlockState());
        for (var block : List.of(Blocks.TUBE_CORAL_WALL_FAN, Blocks.BRAIN_CORAL_WALL_FAN, Blocks.BUBBLE_CORAL_WALL_FAN, Blocks.FIRE_CORAL_WALL_FAN, Blocks.HORN_CORAL_WALL_FAN)) {
            for (Direction dir : horizontal) states.add(block.defaultBlockState().setValue(BlockStateProperties.HORIZONTAL_FACING, dir));
        }
        for (int n = 1; n <= 4; n++) states.add(Blocks.SEA_PICKLE.defaultBlockState().setValue(BlockStateProperties.PICKLES, n));
        for (var block : List.of(Blocks.CAVE_VINES, Blocks.CAVE_VINES_PLANT)) {
            for (boolean berries : List.of(false, true)) states.add(block.defaultBlockState().setValue(BlockStateProperties.BERRIES, berries));
        }
        for (var block : List.of(Blocks.SMALL_DRIPLEAF, Blocks.BIG_DRIPLEAF, Blocks.BIG_DRIPLEAF_STEM)) {
            for (boolean wet : List.of(false, true)) {
                for (var half : List.of(DoubleBlockHalf.LOWER, DoubleBlockHalf.UPPER)) {
                    if (block != Blocks.SMALL_DRIPLEAF && half == DoubleBlockHalf.UPPER) continue;
                    for (Direction dir : horizontal) {
                        var state = block.defaultBlockState().setValue(BlockStateProperties.WATERLOGGED, wet).setValue(BlockStateProperties.HORIZONTAL_FACING, dir);
                        if (block == Blocks.SMALL_DRIPLEAF) state = state.setValue(BlockStateProperties.DOUBLE_BLOCK_HALF, half);
                        states.add(state);
                    }
                }
            }
        }
        // All six pairs have identical placement predicates. Only the
        // baked material changes when the surrounding rock is deepslate.
        for (var ore : List.of(Blocks.DEEPSLATE_COAL_ORE, Blocks.DEEPSLATE_GOLD_ORE, Blocks.DEEPSLATE_REDSTONE_ORE, Blocks.DEEPSLATE_DIAMOND_ORE, Blocks.DEEPSLATE_LAPIS_ORE, Blocks.DEEPSLATE_EMERALD_ORE)) states.add(ore.defaultBlockState());
        for (var dir : List.of(Direction.NORTH, Direction.EAST, Direction.SOUTH, Direction.WEST)) states.add(Blocks.WALL_TORCH.defaultBlockState().setValue(WallTorchBlock.FACING, dir));
        for (var spike : List.of(Blocks.POINTED_DRIPSTONE, Blocks.SULFUR_SPIKE)) for (boolean wet : List.of(false, true)) {
            for (var dir : List.of(Direction.DOWN, Direction.UP)) {
                for (var shape : List.of(SpeleothemThickness.TIP, SpeleothemThickness.TIP_MERGE, SpeleothemThickness.FRUSTUM, SpeleothemThickness.MIDDLE, SpeleothemThickness.BASE)) {
                    states.add(spike.defaultBlockState().setValue(PointedDripstoneBlock.TIP_DIRECTION, dir).setValue(PointedDripstoneBlock.THICKNESS, shape).setValue(PointedDripstoneBlock.WATERLOGGED, wet));
                }
            }
        }
        return states;
    }

    private static int growthFlags(BlockState state) {
        int bits = state.isSolid() ? 1 : 0;
        if (state.is(BlockTags.AZALEA_GROWS_ON)) bits |= 2;
        if (state.is(BlockTags.AZALEA_ROOT_REPLACEABLE)) bits |= 4;
        if (state.is(BlockTags.CANNOT_REPLACE_BELOW_TREE_TRUNK)) bits |= 8;
        if (state.isAir() || state.is(BlockTags.REPLACEABLE_BY_MUSHROOMS)) bits |= 16;
        if (state.is(BlockTags.HUGE_RED_MUSHROOM_CAN_PLACE_ON)) bits |= 32;
        if (state.is(BlockTags.HUGE_BROWN_MUSHROOM_CAN_PLACE_ON)) bits |= 64;
        if (state.is(BlockTags.SUPPORTS_DRY_VEGETATION)) bits |= 128;
        return bits;
    }

    // The lighting and fluid renderers distinguish solid collision, a solid
    // render shape and face occlusion. None is equivalent to light dampening.
    private static int renderFlags(BlockState state, boolean ambientOcclusion) {
        int bits = ambientOcclusion ? 1 : 0;
        if (state.getFluidState().is(FluidTags.WATER)) bits |= 1 << 31;
        if (state.isSolidRender()) bits |= 2;
        if (state.isCollisionShapeFullBlock(EmptyBlockGetter.INSTANCE, BlockPos.ZERO)) bits |= 1 << 30;
        if (state.isSolid()) bits |= 4;
        if (state.getBlock() instanceof HalfTransparentBlock || state.getBlock() instanceof LeavesBlock) bits |= 8;
        for (var face : FACES) {
            var cover = state.getFaceOcclusionShape(face.getOpposite());
            if (cover == Shapes.block()) bits |= 16 << face.ordinal();
            if (cover == Shapes.empty() || cover == Shapes.block()) continue;
            // Horizontal partial shapes can touch the bottom of the column
            // without covering a full source cell. Store the covered height.
            if (face == Direction.DOWN) {
                if (Shapes.blockOccludes(Shapes.block(), cover, face)) bits |= 16;
            } else if (face.getAxis().isHorizontal()) {
                int levels = 0;
                for (int y = 1; y <= 16; y++) {
                    if (!Shapes.blockOccludes(Shapes.box(0, 0, 0, 1, y / 16.0, 1), cover, face)) break;
                    levels = y;
                }
                bits |= levels << (10 + 5 * (face.ordinal() - 2));
            }
        }
        return bits;
    }

    // These properties belong to the loaded registry. In particular, leaves
    // support vines even though they do not hide their neighbors' faces.
    private static int placementFlags(BlockState state) {
        int bits = 0;
        var level = EmptyBlockGetter.INSTANCE;
        for (var face : FACES) {
            if (MultifaceBlock.canAttachTo(level, face, BlockPos.ZERO, state)) bits |= 1 << face.ordinal();
        }
        if (state.isAir() || state.is(BlockTags.REPLACEABLE_BY_TREES)) bits |= 1 << 6;
        if (state.is(BlockTags.SUPPORTS_VEGETATION)) bits |= 1 << 7;
        if (state.is(BlockTags.SUPPORTS_SUGAR_CANE)) bits |= 1 << 8;
        if (state.is(BlockTags.SUPPORTS_BAMBOO)) bits |= 1 << 9;
        if (state.is(BlockTags.BENEATH_BAMBOO_PODZOL_REPLACEABLE)) bits |= 1 << 10;
        if (state.canBeReplaced()) bits |= 1 << 11;
        if (state.isSolidRender()) bits |= 1 << 12;
        if (state.is(BlockTags.LOGS)) bits |= 1 << 13;
        if (state.is(BlockTags.LEAVES)) bits |= 1 << 14;
        if (state.is(BlockTags.BLOCKS_MOTION_IN_HEIGHTMAP)) bits |= 1 << 15;
        return bits;
    }

    private static void appendRotations(List<BlockState> states, Path root) throws IOException {
        var indices = new LinkedHashMap<BlockState, Integer>();
        for (int i = 0; i < states.size(); i++) indices.putIfAbsent(states.get(i), i);
        try (var out = new DataOutputStream(Files.newOutputStream(root.resolve("template-rotations.be")))) {
            for (String text : Files.readAllLines(root.resolve("template-states.txt"))) {
                BlockState state = BlockStateParser.parseForBlock(BuiltInRegistries.BLOCK, text, false).blockState();
                for (var rotation : Rotation.values()) {
                    BlockState rotated = state.rotate(rotation);
                    int index = indices.computeIfAbsent(rotated, value -> {
                        states.add(value);
                        return states.size() - 1;
                    });
                    out.writeInt(index);
                }
            }
        } catch (CommandSyntaxException failure) {
            throw new IOException("Invalid block state in template resources", failure);
        }
        if (states.size() > 16384) throw new IOException("Too many template variants for the 16-bit model key");
    }

    // The six light-occlusion shapes, together with dampening, determine
    // whether light can cross a shared face in either direction. Hundreds
    // of stairs and slabs share a small number of such classes.
    private record LightClass(int dampening, List<List<AABB>> faces) {}

    private static void writeLightClasses(List<BlockState> states, Path root) throws IOException {
        var classes = new LinkedHashMap<LightClass, Integer>();
        var examples = new ArrayList<BlockState>();
        byte[] index = new byte[states.size()];
        byte[] opacity = new byte[256];
        byte[] blocked = new byte[256 * 256];
        for (int i = 0; i < 16; i++) {
            examples.add(Blocks.AIR.defaultBlockState());
            opacity[i] = (byte) i;
        }
        for (int i = 0; i < states.size(); i++) {
            BlockState state = states.get(i);
            var faces = Arrays.stream(FACES).map(face -> LightEngine.getOcclusionShape(state, face).toAabbs()).toList();
            int id = state.getLightDampening();
            if (faces.stream().anyMatch(face -> !face.isEmpty())) {
                id = classes.computeIfAbsent(new LightClass(id, faces), key -> {
                    examples.add(state);
                    return examples.size() - 1;
                });
                if (id >= 256) throw new IOException("Too many light occlusion shapes");
                opacity[id] = (byte) state.getLightDampening();
            }
            index[i] = (byte) id;
        }
        for (int i = 0; i < examples.size(); i++) for (int j = 0; j < examples.size(); j++) {
            for (Direction face : FACES) {
                var from = LightEngine.getOcclusionShape(examples.get(i), face);
                var to = LightEngine.getOcclusionShape(examples.get(j), face.getOpposite());
                if (Shapes.faceShapeOccludes(from, to)) blocked[256 * i + j] |= (byte) (1 << face.ordinal());
            }
        }
        try (var out = Files.newOutputStream(root.resolve("light-shapes.bin"))) {
            out.write(opacity);
            out.write(blocked);
            out.write(index);
        }
        try (var out = new BufferedOutputStream(Files.newOutputStream(root.resolve("support-top.bin")))) {
            for (BlockState state : states) out.write(state.isFaceSturdy(EmptyBlockGetter.INSTANCE, BlockPos.ZERO, Direction.UP) ? 1 : 0);
        }
        // A sea pickle accepts partial top collision. Ceiling plants
        // use the small center support shape on the opposite face.
        try (var out = new BufferedOutputStream(Files.newOutputStream(root.resolve("feature-support.bin")))) {
            for (var state : states) {
                var level = EmptyBlockGetter.INSTANCE;
                var solid = state.getCollisionShape(level, BlockPos.ZERO);
                int bits = !solid.getFaceShape(Direction.UP).isEmpty() || state.isFaceSturdy(level, BlockPos.ZERO, Direction.UP) ? 1 : 0;
                if (!state.is(BlockTags.UNSTABLE_BOTTOM_CENTER) && state.isFaceSturdy(level, BlockPos.ZERO, Direction.DOWN, SupportType.CENTER)) bits |= 2;
                if (state.is(BlockTags.MOSS_REPLACEABLE)) bits |= 4;
                if (state.is(BlockTags.LUSH_GROUND_REPLACEABLE)) bits |= 8;
                if (state.is(BlockTags.SUPPORTS_SMALL_DRIPLEAF)) bits |= 16;
                if (state.is(BlockTags.SUPPORTS_BIG_DRIPLEAF)) bits |= 32;
                if (state.isFaceSturdy(level, BlockPos.ZERO, Direction.DOWN)) bits |= 64;
                if (state.isFaceSturdy(level, BlockPos.ZERO, Direction.UP, SupportType.CENTER)) bits |= 128;
                out.write(bits);
            }
        }
        // Waterlogged vegetation uses the opposite sturdy face of each
        // neighbor. The multiface attachment test has different semantics.
        try (var out = new BufferedOutputStream(Files.newOutputStream(root.resolve("structure-support.bin")))) {
            for (var state : states) {
                int bits = state.is(BlockTags.FEATURES_CANNOT_REPLACE) ? 64 : 0;
                for (Direction face : FACES) {
                    if (state.isFaceSturdy(EmptyBlockGetter.INSTANCE, BlockPos.ZERO, face.getOpposite())) bits |= 1 << face.ordinal();
                }
                out.write(bits);
            }
        }
        // SnowLayerBlock tests the collision face and its own tags. A
        // motion-blocking cell can still be a fence or a bottom slab.
        try (var out = new BufferedOutputStream(Files.newOutputStream(root.resolve("support-snow.bin")))) {
            for (BlockState state : states) {
                boolean full = Block.isFaceFull(state.getCollisionShape(EmptyBlockGetter.INSTANCE, BlockPos.ZERO), Direction.UP);
                boolean packed = state.is(Blocks.SNOW) && state.getValue(SnowLayerBlock.LAYERS) == 8;
                boolean holds = !state.is(BlockTags.CANNOT_SUPPORT_SNOW_LAYER) && (state.is(BlockTags.SUPPORT_OVERRIDE_SNOW_LAYER) || full || packed);
                out.write(holds ? 1 : 0);
            }
        }
    }

    // The per-step index is part of each feature's random seed. Rebuild
    // it from the Overworld registry in generator order, without querying
    // a position, forcing a chunk load or inspecting a generated feature.
    private static void writeFeatureOrder(Minecraft mc, Path root) throws IOException {
        var world = mc.getSingleplayerServer().overworld();
        var generator = world.getChunkSource().getGenerator();
        var possible = List.copyOf(generator.getBiomeSource().possibleBiomes());
        var steps = FeatureSorter.buildFeaturesPerStep(possible, b -> generator.getBiomeGenerationSettings(b).features(), true);
        var registry = world.registryAccess().lookupOrThrow(Registries.PLACED_FEATURE);
        try (var writer = Files.newBufferedWriter(root.resolve("indices.txt"))) {
            for (int step = 0; step < steps.size(); step++) {
                var features = steps.get(step).features();
                for (int index = 0; index < features.size(); index++) {
                    var name = registry.getKey(features.get(index));
                    if (name == null) throw new IOException("Unregistered feature at step " + step + ", index " + index);
                    writer.write(step + " " + index + " " + name);
                    writer.newLine();
                }
            }
        }
    }

    public static void write(Minecraft mc, Path root) throws IOException {
        writeFeatureOrder(mc, root);
        var states = states();
        RegionMonuments.write(root, states);
        RegionTemples.write(root);
        appendRotations(states, root);
        writeLightClasses(states, root);
        var water = mc.getModelManager().getFluidStateModelSet().get(Blocks.WATER.defaultBlockState().getFluidState());
        try (var out = new DataOutputStream(Files.newOutputStream(root.resolve("fluid-sprites.be")))) {
            var overlay = water.overlayMaterial() == null ? water.flowingMaterial() : water.overlayMaterial();
            for (var sprite : List.of(water.stillMaterial().sprite(), water.flowingMaterial().sprite(), overlay.sprite())) {
                out.writeFloat(sprite.getU0());
                out.writeFloat(sprite.getV0());
                out.writeFloat(sprite.getU1());
                out.writeFloat(sprite.getV1());
            }
        }
        // Structure placement uses the index within its decoration step.
        // The server registry supplies that order, independently of world seed.
        var registry = mc.getSingleplayerServer().registryAccess().lookupOrThrow(Registries.STRUCTURE);
        var byStep = new HashMap<Integer, Integer>();
        try (var writer = Files.newBufferedWriter(root.resolve("structure-indices.txt"))) {
            for (var structure : registry) {
                int step = structure.step().ordinal();
                int index = byStep.merge(step, 1, Integer::sum) - 1;
                writer.write(step + " " + index + " " + registry.getKey(structure));
                writer.newLine();
            }
        }
        Files.write(root.resolve("region-states.txt"), states.stream().map(s -> BuiltInRegistries.BLOCK.getKey(s.getBlock()).toString()).toList());
        try (var out = new DataOutputStream(new BufferedOutputStream(Files.newOutputStream(root.resolve("region-models.be"))));
             var info = new DataOutputStream(Files.newOutputStream(root.resolve("state-info.be")));
             var placement = new DataOutputStream(Files.newOutputStream(root.resolve("region-placement.be")));
             var fullShape = Files.newOutputStream(root.resolve("region-template-full.bin"));
             var growth = Files.newOutputStream(root.resolve("region-growth.bin"));
             var emitted = Files.newOutputStream(root.resolve("region-emission.bin"));
             var sides = new BufferedOutputStream(Files.newOutputStream(root.resolve("region-sides.bin")))) {
            for (int id = 0; id < states.size(); id++) {
                var state = states.get(id);
                placement.writeShort(placementFlags(state));
                growth.write(growthFlags(state));
                fullShape.write(!state.getBlock().hasDynamicShape() && state.isCollisionShapeFullBlock(EmptyBlockGetter.INSTANCE, BlockPos.ZERO) ? 1 : 0);
                emitted.write(state.getLightEmission());
                for (var neighbor : states) for (var f : FACES) sides.write(Block.shouldRenderFace(state, neighbor, f) ? 1 : 0);
                var model = mc.getModelManager().getBlockStateModelSet().get(state);
                for (int variant = 0; variant < 4; variant++) {
                    long seed = 0;
                    while (new Random(seed).nextInt(4) != variant) seed++;
                    var parts = new ArrayList<BlockStateModelPart>();
                    model.collectParts(RandomSource.createThreadLocalInstance(seed), parts);
                    if (variant == 0) {
                        info.writeFloat(state.getShadeBrightness(EmptyBlockGetter.INSTANCE, BlockPos.ZERO));
                        info.writeInt(state.getLightDampening());
                        info.writeInt(state.isLightPermeable() ? 1 : 0);
                        info.writeInt(renderFlags(state, state.getLightEmission() == 0 && !parts.isEmpty() && parts.getFirst().useAmbientOcclusion()));
                    }
                    for (var part : parts) for (int f = 0; f < 7; f++) {
                        var face = f < 6 ? FACES[f] : null;
                        for (var q : part.getQuads(face)) {
                            var material = q.materialInfo();
                            var shade = material.shadeDirectionOverride();
                            out.writeInt(((shade == null ? q.direction() : shade).ordinal() << 16) | (id * 4 + variant));
                            out.writeInt(face == null ? -1 : f);
                            out.writeInt(q.direction().ordinal());
                            out.writeInt(material.layer().ordinal());
                            out.writeInt(material.tintIndex());
                            for (int k = 0; k < 4; k++) {
                                var p = q.position(k);
                                out.writeFloat(p.x());
                                out.writeFloat(p.y());
                                out.writeFloat(p.z());
                                out.writeFloat(UVPair.unpackU(q.packedUV(k)));
                                out.writeFloat(UVPair.unpackV(q.packedUV(k)));
                            }
                        }
                    }
                }
            }
        }
    }
}
