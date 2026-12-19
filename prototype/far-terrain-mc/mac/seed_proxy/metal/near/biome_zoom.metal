// Distances to dislocated quart centers share a denominator of 10240.
// A strict integer difference exceeds the error of the vanilla binary64 sum.
// Equal numerators are reported so a caller can refine those rare samples.
inline ulong biome_step(ulong state, ulong coord) {
    return state * (state * 6364136223846793005ul + 1442695040888963407ul) + coord;
}
inline int biome_jitter(ulong value) {
    return (int((value >> 24) & 1023ul) - 512) * 9;
}
inline int3 biome_quart(ulong key, int3 p, thread bool &tie) {
    int3 base = (p - 2) >> 2, rel = (p - 2) & 3;
    uint best = 0xffffffffu;
    int3 selected = base;
    tie = false;
    for (int i = 0; i < 8; ++i) {
        int3 corner = int3(i >> 2, (i >> 1) & 1, i & 1);
        int3 pos = base + corner;
        ulong state = key;
        for (int k = 0; k < 2; ++k) {
            state = biome_step(state, ulong(long(pos.x)));
            state = biome_step(state, ulong(long(pos.y)));
            state = biome_step(state, ulong(long(pos.z)));
        }
        int x = biome_jitter(state);
        state = biome_step(state, key);
        int y = biome_jitter(state);
        int z = biome_jitter(biome_step(state, key));
        int3 distance = (rel - corner * 4) * 2560 + int3(x, y, z);
        uint score = uint(distance.x * distance.x + distance.y * distance.y + distance.z * distance.z);
        if (score < best) {
            best = score;
            selected = pos;
            tie = false;
        } else if (score == best) {
            tie = true;
        }
    }
    return selected;
}

// Guava hashes eight little-endian seed bytes and returns the first eight
// digest bytes in little-endian order. One SHA-256 block is sufficient.
kernel void world_zoom_seed(constant ulong &world, device ulong &key, uint i [[thread_position_in_grid]]) {
    if (i)
        return;
    const uint round[64] = {0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2};
    uint w[64] = {};
    w[0] = as_type<uint>(as_type<uchar4>(uint(world)).wzyx);
    w[1] = as_type<uint>(as_type<uchar4>(uint(world >> 32)).wzyx);
    w[2] = 0x80000000;
    w[15] = 64;
    for (int k = 16; k < 64; k++) {
        uint x = w[k - 15], y = w[k - 2];
        w[k] = (rotate(x, 25u) ^ rotate(x, 14u) ^ (x >> 3)) + w[k - 16] + (rotate(y, 15u) ^ rotate(y, 13u) ^ (y >> 10)) + w[k - 7];
    }
    uint a = 0x6a09e667, b = 0xbb67ae85, c = 0x3c6ef372, d = 0xa54ff53a;
    uint e = 0x510e527f, f = 0x9b05688c, g = 0x1f83d9ab, h = 0x5be0cd19;
    for (int k = 0; k < 64; k++) {
        uint t = h + (rotate(e, 26u) ^ rotate(e, 21u) ^ rotate(e, 7u)) + ((e & f) ^ (~e & g)) + round[k] + w[k];
        uint u = (rotate(a, 30u) ^ rotate(a, 19u) ^ rotate(a, 10u)) + ((a & b) ^ (a & c) ^ (b & c));
        h = g;
        g = f;
        f = e;
        e = d + t;
        d = c;
        c = b;
        b = a;
        a = t + u;
    }
    uint lo = as_type<uint>(as_type<uchar4>(a + 0x6a09e667u).wzyx);
    uint hi = as_type<uint>(as_type<uchar4>(b + 0xbb67ae85u).wzyx);
    key = ulong(lo) | (ulong(hi) << 32);
}
inline void near_climate_parameters(int3 quart, device const PerlinOctave *oct, device const StackLayer *layers, thread int *q) {
    int3 block = quart * 4;
    RouterTables t{oct, layers};
    ClimateColumns cols{t, block.x, 0, block.z};
    float k[6] = {cols.n230(), cols.n232(), cols.n17(), cols.n20(), cols.n36(), cols.n23()};
    ClimateAtSurface e{t, block.x, block.y, block.z, k};
    float climate[6] = {e.n231(), e.n233(), e.n223(), e.n226(), e.n38(), e.n228()};
    for (int j = 0; j < 6; j++)
        q[j] = int(climate[j] * 10000.f);
    q[6] = 0;
}
inline long climate_distance(device const int *node, thread const int *q) {
    long dist = 0;
    for (int k = 0; k < 7; k++) {
        long d = max(0, max(node[k] - q[k], q[k] - node[7 + k]));
        dist += d * d;
    }
    return dist;
}
struct ClimateMatch {
    int leaf, biome;
    long minimum;
    bool tiedLeaf, tiedBiome;
};
inline ClimateMatch closest_climate(device const int *tree, thread const int *q) {
    device const int *nodes = tree + 2, *children = nodes + 17 * tree[1];
    int2 stack[16];
    int sp = 1;
    stack[0] = int2(tree[0], 0);
    ClimateMatch result = {-1, -1, 0x7fffffffffffffffl, false, false};
    while (sp) {
        thread int2 &frame = stack[sp - 1];
        device const int *parent = nodes + 17 * frame.x;
        if (frame.y >= parent[15]) {
            --sp;
            continue;
        }
        int idx = children[parent[14] + frame.y++];
        device const int *node = nodes + 17 * idx;
        long d = climate_distance(node, q);
        if (d > result.minimum)
            continue;
        if (node[16] < 0) {
            stack[sp++] = int2(idx, 0);
            continue;
        }
        if (d < result.minimum)
            result = {idx, node[16], d, false, false};
        else {
            result.tiedLeaf = true;
            result.tiedBiome |= result.biome != node[16];
        }
    }
    return result;
}
// The stock chunk visits sections bottom-up and quarts in X,Y,Z order.
// Only tied nearest leaves can carry a previous choice across a query.
inline int3 near_slot_quart(int3 quart, int slot) {
    return int3((quart.x & ~3) + ((slot >> 4) & 3), -16 + (slot >> 6) * 4 + ((slot >> 2) & 3), (quart.z & ~3) + (slot & 3));
}
inline int climate_at_quart(int3 quart, device const PerlinOctave *oct, device const StackLayer *layers, device const int *tree) {
    quart.y = clamp(quart.y, -16, 79);
    int q[7];
    near_climate_parameters(quart, oct, layers, q);
    auto match = closest_climate(tree, q);
    if (!match.tiedBiome)
        return match.biome;
    int slot = ((quart.y + 16) >> 2) * 64 + (quart.x & 3) * 16 + (quart.y & 3) * 4 + (quart.z & 3);
    int first = slot, previous = match.leaf;
    while (first > 0) {
        --first;
        near_climate_parameters(near_slot_quart(quart, first), oct, layers, q);
        auto m = closest_climate(tree, q);
        previous = m.leaf;
        if (!m.tiedLeaf)
            break;
    }
    device const int *nodes = tree + 2;
    for (int i = first + 1; i <= slot; i++) {
        near_climate_parameters(near_slot_quart(quart, i), oct, layers, q);
        auto step = closest_climate(tree, q);
        if (climate_distance(nodes + 17 * previous, q) > step.minimum)
            previous = step.leaf;
    }
    return nodes[17 * previous + 16];
}
kernel void near_biomes(device const int4 *positions, device const ulong &key, device const PerlinOctave *oct, device const StackLayer *layers, device const int *tree, device int *result, uint i [[thread_position_in_grid]]) {
    int3 xyz = positions[i].xyz;
    bool tie;
    int3 q = biome_quart(key, xyz, tie);
    result[i * 6] = q.x;
    result[i * 6 + 1] = q.y;
    result[i * 6 + 2] = q.z;
    result[i * 6 + 3] = int(tie);
    result[i * 6 + 4] = climate_at_quart(q, oct, layers, tree);
    result[i * 6 + 5] = climate_at_quart(xyz >> 2, oct, layers, tree);
}
