kernel void near_surface_material(device const int2 *xz [[buffer(0)]], device const PerlinOctave *oct [[buffer(1)]], device const StackLayer *layers [[buffer(2)]], device const int2 *surface [[buffer(3)]], device const int *tree [[buffer(4)]], device const int *palette [[buffer(5)]], device int *results [[buffer(6)]], device const ulong &zoom [[buffer(7)]], uint id [[thread_position_in_grid]]) {
    int2 p = xz[id], s = surface[id];
    bool tie;
    int3 q = biome_quart(zoom, int3(p.x, s.x + 1, p.y), tie);
    int biome = climate_at_quart(q, oct, layers, tree), canopy = palette[3 * biome], sprite = s.y ? 6 : palette[3 * biome + 1];
    if (biome == 26 && !s.y) {
        canopy = -1;
        sprite = 5;
    }
    uint grass = uint(palette[3 * biome + 2]);
    uint rgb = sprite == 0 ? grass : sprite == 1 ? 0x65a14e
                                 : sprite == 2   ? 0x619961
                                 : sprite == 6   ? 0x3f76e4
                                                 : 0xffffff;
    uint color = 0xff000000u | ((rgb & 255u) << 16) | (rgb & 0xff00u) | (rgb >> 16);
    device int *out = results + id * 6;
    out[0] = s.x;
    out[1] = s.y;
    out[2] = biome;
    out[3] = s.x + 1 + (s.y ? 0 : canopy);
    out[4] = sprite;
    out[5] = as_type<int>(color);
}
