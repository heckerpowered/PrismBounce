kernel void near_surface_material(device const int2 *xz [[buffer(0)]], device const PerlinOctave *oct [[buffer(1)]], device const StackLayer *layers [[buffer(2)]], device const int2 *surface [[buffer(3)]], device const int *tree [[buffer(4)]], device const int *palette [[buffer(5)]], device int *results [[buffer(6)]], device const ulong &zoom [[buffer(7)]], uint id [[thread_position_in_grid]]) {
    int2 p = xz[id], s = surface[id];
    bool tie;
    int3 q = biome_quart(zoom, int3(p.x, s.x + 1, p.y), tie);
    int placementBiome = climate_at_quart(q, oct, layers, tree);
    int surfaceBiome = climate_at_quart(biome_quart(zoom, int3(p.x, s.x, p.y), tie), oct, layers, tree);
    constant const StackRef2 &powder = stacks[33];
    float noise = stack_get(layers + powder.first, powder.count, oct, Wide(p.x), Wide(0), Wide(p.y));
    int soil = surfaceBiome == 26 && !s.y ? (noise >= 0.35f && noise <= 0.6f ? 2 : 1) : 0;
    device int *dst = results + 6 * id;
    dst[0] = s.x;
    dst[1] = s.y;
    dst[2] = placementBiome;
    dst[3] = surfaceBiome;
    dst[4] = soil;
    dst[5] = as_type<int>(noise);
}
