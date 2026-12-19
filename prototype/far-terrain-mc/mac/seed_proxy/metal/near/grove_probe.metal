// One candidate per chunk, in isolation. Mode 0 is open on snow, 1 has a
// stone obstruction at trunk Y+3, and 2 has a failing substrate.
kernel void grove_probe(constant ulong &world, constant uint2 &feature, device const int *input, device int *records, device uchar *occupancy, uint i [[thread_position_in_grid]]) {
    int2 chunk = int2(input[3 * i], input[3 * i + 1]);
    int mode = input[3 * i + 2];
    DecorationRandom rng = grove_stream(world, chunk, feature.x, feature.y);
    int count = 10 + int(rng.below(10) >= 9);
    int x = chunk.x * 16 + int(rng.below(16));
    int z = chunk.y * 16 + int(rng.below(16));
    bool pine = select_grove_pine(rng);
    ConiferCrown tree;
    if (mode != 2) {
        ConiferSize size = size_grove_tree(rng, pine);
        if (mode == 0)
            tree = grow_grove_tree(rng, size);
    }
    records[5 * i] = count;
    records[5 * i + 1] = x;
    records[5 * i + 2] = z;
    records[5 * i + 3] = int(mode == 0);
    records[5 * i + 4] = as_type<int>(rng.bits(32));
    for (int j = 0; j < 1296; j++)
        occupancy[i * 1296 + j] = mode == 0 ? grove_tree_block(tree, int3(j % 9 - 4, j / 81, (j / 9) % 9 - 4)) : 0;
}
