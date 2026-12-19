// Sparse columns are addressed in world coordinates. Masks represent y=surface+1 through surface+64.
struct GroveGround {
    int y, wet, biome, surfaceBiome, snowySoil, powderNoise;
};
struct GroveColumn {
    ulong logMask, leafMask, snowMask;
};
inline int forest_column(int2 xz, constant int4 &domain, device const int *tiles) {
    int2 c = (xz >> 4) - domain.xy;
    if (any(c < 0) || any(c >= domain.zw))
        return -1;
    int tile = tiles[c.y * domain.z + c.x];
    return tile < 0 ? -1 : tile * 256 + (xz.y & 15) * 16 + (xz.x & 15);
}
inline ulong forest_bit(int dy) { return dy >= 1 && dy <= 64 ? 1ul << (dy - 1) : 0ul; }
inline bool grove_floor(GroveGround g) { return g.biome == 26 && !g.wet; }
inline uchar forest_state(int j, int y, device const GroveGround *ground, device const GroveColumn *forest) {
    if (j < 0)
        return 0;
    int dy = y - ground[j].y;
    if (dy <= 0)
        return 10;
    ulong b = forest_bit(dy);
    if (forest[j].logMask & b)
        return 1;
    if (forest[j].leafMask & b)
        return 2;
    return (forest[j].snowMask & b) ? 3 : 0;
}
// The two-layer clearance permits logs and leaves. Solid terrain enters this test before crown RNG.
inline bool grove_clear(int2 xz, int base, ConiferSize size, constant int4 &domain, device const int *tiles, device const GroveGround *ground) {
    if (base < -63 || base + size.height + 1 > 320)
        return false;
    for (int dz = -2; dz <= 2; dz++)
        for (int dx = -2; dx <= 2; dx++) {
            int j = forest_column(xz + int2(dx, dz), domain, tiles);
            if (j < 0 || ground[j].y >= base + ((dx == 0 && dz == 0) ? 0 : 2))
                return false;
        }
    return true;
}
kernel void write_grove_row(constant ulong &world, constant int4 &domain, device const int *tiles, device const GroveGround *ground, device GroveColumn *forest, constant int &row, device int4 *stats, uint i [[thread_position_in_grid]]) {
    if (i)
        return;
    for (int cx = 0; cx < domain.z; cx++) {
        int tile = tiles[row * domain.z + cx];
        if (tile < 0)
            continue;
        int2 chunk = domain.xy + int2(cx, row);
        auto random = grove_stream(world, chunk, 9, 47);
        int attempts = 10 + int(random.below(10) >= 9);
        int4 record = 0;
        for (int trial = 0; trial < attempts; trial++) {
            int x = 16 * chunk.x + int(random.below(16));
            int z = 16 * chunk.y + int(random.below(16));
            int j = tile * 256 + (z & 15) * 16 + (x & 15);
            GroveGround g = ground[j];
            // Powder snow raises WORLD_SURFACE_WG but does not raise OCEAN_FLOOR_WG.
            // In 26.3 this filter runs before the biome selector consumes any randomness.
            if (!grove_floor(g) || g.snowySoil == 2)
                continue;
            record.x++;
            bool pine = select_grove_pine(random);
            if (!g.snowySoil || forest[j].logMask || forest[j].leafMask)
                continue;
            auto size = size_grove_tree(random, pine);
            int base = g.y + 1;
            if (!grove_clear(int2(x, z), base, size, domain, tiles, ground))
                continue;
            auto tree = grow_grove_tree(random, size);
            record.y++;
            for (int dz = -4; dz <= 4; dz++)
                for (int dx = -4; dx <= 4; dx++) {
                    int col = forest_column(int2(x + dx, z + dz), domain, tiles);
                    if (col < 0)
                        continue;
                    for (int y = 0; y < 16; y++) {
                        uchar state = grove_tree_block(tree, int3(dx, y, dz));
                        if (!state)
                            continue;
                        int dy = base + y - ground[col].y;
                        ulong b = forest_bit(dy);
                        if (!b) {
                            if (dy > 64)
                                record.z++;
                            continue;
                        }
                        if (state == 1) {
                            forest[col].logMask |= b;
                            forest[col].leafMask &= ~b;
                        } else if (!(forest[col].logMask & b))
                            forest[col].leafMask |= b;
                        forest[col].snowMask &= ~b;
                    }
                }
        }
        // FreezeTopLayerFeature comes after vegetation within this writer.
        // This subset handles unlit dry grove ground and canopy. Adjacent biome features remain unresolved.
        for (int k = 0; k < 256; k++) {
            int col = tile * 256 + k;
            if (!grove_floor(ground[col]))
                continue;
            ulong tree = forest[col].logMask | forest[col].leafMask;
            int top = tree ? 64 - int(clz(tree)) : 0;
            if (top || ground[col].snowySoil != 2)
                forest[col].snowMask |= forest_bit(top + 1);
        }
        stats[tile] = record;
    }
}
struct ModelVertex {
    float x, y, z;
    uint color;
    float u, v;
    uint light;
};
struct WorldQuad {
    int x, y, z, layer;
    ModelVertex corners[4];
};
inline uint shade_model(int face, int state) {
    float shade = face == 0 ? .5f : face == 1            ? 1.f
                                : face == 4 || face == 5 ? .6f
                                                         : .8f;
    float3 tint = state == 2 ? float3(97, 153, 97) : float3(255);
    uint3 rgb = uint3(tint * shade);
    return rgb.x | (rgb.y << 8) | (rgb.z << 16) | 0xff000000u;
}
kernel void mesh_grove(device const GroveGround *ground, device const GroveColumn *forest, constant int4 &domain, device const int *tiles, device const int2 *chunks, device const uchar *farFlag, device const LocalBlockQuad *models, device const uchar *sides, device const uint *ranges, device WorldQuad *output, device uint *counts, device const uint *offsets, constant uint2 &params, uint j [[thread_position_in_grid]]) {
    int tile = int(j) / 256;
    int2 xz = chunks[tile] * 16 + int2(j & 15, (j >> 4) & 15);
    float2 delta = float2(xz) + .5f - float2(3072.5f, 512.5f);
    uint n = 0;
    if (!farFlag[tile] || dot(delta, delta) > 1536.f * 1536.f) {
        counts[j] = 0;
        return;
    }
    int base = ground[j].y;
    bool grove = grove_floor(ground[j]);
    int neighbors[6];
    for (uint f = 0; f < 6; f++)
        neighbors[f] = forest_column(xz + side_offset[f].xz, domain, tiles);
    int low = base;
    if (grove)
        for (int f = 2; f < 6; f++)
            if (neighbors[f] >= 0)
                low = min(low, ground[neighbors[f]].y + 1);
    ulong occupied = forest[j].leafMask | forest[j].logMask | forest[j].snowMask;
    int high = occupied ? base + 64 - int(clz(occupied)) : base;
    for (int y = low; y <= high; y++) {
        uint state = forest_state(j, y, ground, forest);
        if (!state || (state == 10 && !grove))
            continue;
        uchar adj[6];
        for (int f = 0; f < 6; f++)
            adj[f] = forest_state(neighbors[f], y + side_offset[f].y, ground, forest);
        for (uint k = ranges[state]; k < ranges[state + 1]; k++) {
            LocalBlockQuad model = models[k];
            if (!model_face_visible(state, model.cull, adj, sides, 11))
                continue;
            // All ten stock templates have outward winding. Use the first vertex's exact plane.
            float3 first = float3(as_type<float>(model.attributes[0][0]), as_type<float>(model.attributes[0][1]), as_type<float>(model.attributes[0][2]));
            int3 pos = int3(xz.x, y, xz.y);
            if (dot(float3(side_offset[model.face]), float3(3072.5f, 152.f, 512.5f) - (float3(pos) + first)) < -.001f)
                continue;
            if (params.x) {
                int3 origin = (pos >> 4) * 16;
                WorldQuad quad;
                quad.x = origin.x;
                quad.y = origin.y;
                quad.z = origin.z;
                quad.layer = model.layer;
                LocalBlockQuad local = place_model_quad(models[k], pos - origin);
                for (int a = 0; a < 4; a++)
                    quad.corners[a] = {as_type<float>(local.attributes[a][0]), as_type<float>(local.attributes[a][1]), as_type<float>(local.attributes[a][2]), shade_model(model.face, state), as_type<float>(local.attributes[a][3]), as_type<float>(local.attributes[a][4]), 0x00f00000u};
                output[offsets[j] + n] = quad;
            }
            n++;
        }
    }
    counts[j] = n;
}
