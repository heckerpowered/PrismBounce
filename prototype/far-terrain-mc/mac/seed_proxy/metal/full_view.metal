// Each band uses only the native depth and depths of bands generated in this run.
struct Band {
    uint first, rows, columns, tiles;
    float nearRadius, farRadius, startRadius, joinRadius;
    uint rowsPerFloor;
};
struct RayBearing {
    Wide sine, cosine, edge;
};
struct TileDraw {
    int x, y, z, first, count;
};
inline Wide cold_radius(Wide radius, RayBearing bearing, constant Band &b) {
    if (radius.hi >= b.joinRadius) return radius;
    Wide blend = (radius - Wide(b.startRadius)) / Wide(b.joinRadius - b.startRadius);
    return bearing.edge + (Wide(b.joinRadius) - bearing.edge) * blend;
}
inline int lower_bin(float angle, device const float *angles, uint count) {
    uint lo = 0, hi = count - 1;
    while (hi > lo + 1) {
        uint m = (lo + hi) / 2;
        if (angles[m] <= angle)
            lo = m;
        else
            hi = m;
    }
    return int(lo);
}
kernel void band_floors(device const float *depths, constant Camera &cam, device const float *angles, constant Band &b, device atomic_int *floors,
                        uint pixel [[thread_position_in_grid]]) {
    // A whole pixel footprint contains all 17 jitter positions. Reversed Z
    // requires the minimum depth to reject a sample at every position.
    float z = depths[pixel];
    for (uint i = 1; i < 17 && z > 0; i++)
        z = min(z, depths[i * 960 * 540 + pixel]);
    float2 at = float2(pixel % 960 + .5f, 539 - pixel / 960 + .5f);
    float4 p = cam.projection;
    float3 ray = rotate_inv(cam, float3((2 * at.x / 960 - 1) / p.x, (1 - 2 * at.y / 540) / p.y, -1));
    float3 e = (abs(cam.inv[0].xyz) * (2.f / (960 * p.x)) + abs(cam.inv[1].xyz) * (2.f / (540 * p.y))) * .501f + 5e-7f;
    float h0 = length(max(float2(0), abs(ray.xz) - e.xz)), h1 = length(abs(ray.xz) + e.xz);
    z -= 2.5e-7f;
    float far = z > 0 ? min(b.farRadius, p.w * h1 / (2 * z + p.z - 1) + 2.f) : b.farRadius;
    if (far < b.nearRadius)
        return;
    float s0 = min((ray.y - e.y) / h0, (ray.y - e.y) / h1), s1 = max((ray.y + e.y) / h0, (ray.y + e.y) / h1);
    float bottom = cam.eye.y + min(b.nearRadius * s0, far * s0), top = cam.eye.y + max(b.nearRadius * s1, far * s1);
    if (bottom > 333 || top < -65)
        return;
    float a = atan2(ray.x, ray.z), da = asin(length(e.xz) / h0) + 3e-6f;
    if (a + da < angles[0] || a - da > angles[b.columns])
        return;
    int from = lower_bin(a - da, angles, b.columns + 1), to = lower_bin(a + da, angles, b.columns + 1);
    for (int c = from; c <= to; c++)
        atomic_fetch_min_explicit(floors + c, max(-65, int(floor(bottom)) - 1), memory_order_relaxed);
}
inline int2 terrain_xz(device const Wide *radii, device const RayBearing *bearings, constant Camera &cam, constant Band &b, uint r, uint c) {
    RayBearing bearing = bearings[c];
    Wide d = cold_radius(radii[r], bearing, b);
    return int2(mth_floor(polar_coord(d, bearing.sine, cam.eye.x)), mth_floor(polar_coord(d, bearing.cosine, cam.eye.z)));
}
kernel void band_sites(device const Wide *radii, device const RayBearing *bearings, constant Camera &cam, constant Band &b, device const int *floors,
                       device const uchar *active, constant uint &narrow, device atomic_uint *count, device uint *ids, device int2 *xz, device short *cuts,
                       uint i [[thread_position_in_grid]]) {
    uint stride = b.columns + 1, r = i / stride, c = i % stride;
    // A vertex at a radial or angular partition is shared by all four
    // incident cells. Bounds are valid for the union only after taking
    // the least restrictive threshold from both sides of each seam.
    uint before = (max(r,1u)-1)/b.rowsPerFloor*b.columns;
    uint after = min(r,b.rows-1)/b.rowsPerFloor*b.columns;
    int low = c ? min(floors[before+c-1],floors[after+c-1]) : 512;
    if (c < b.columns) low=min(low,min(floors[before+c],floors[after+c]));
    if (low > 333)
        return;
    if (narrow && !((r < b.rows && c < b.columns && active[r * b.columns + c]) || (r < b.rows && c && active[r * b.columns + c - 1]) ||
                    (r && c < b.columns && active[(r - 1) * b.columns + c]) || (r && c && active[(r - 1) * b.columns + c - 1])))
        return;
    uint j = atomic_fetch_add_explicit(count, 1, memory_order_relaxed);
    ids[j] = i;
    xz[j] = terrain_xz(radii, bearings, cam, b, b.first + r, c);
    cuts[j] = short(clamp(low - 13, -64, 319));
}
kernel void band_cells(device const int *floor, device const short *top, device uchar *active, constant Band &b, uint i [[thread_position_in_grid]]) {
    uint col = i % b.columns, p = i + i / b.columns, step = b.columns + 1;
    int limit = floor[(i/b.columns)/b.rowsPerFloor*b.columns+col];
    active[i] = limit <= 333 && max(max(top[p],top[p+1]),max(top[p+step],top[p+step+1])) >= limit;
}
struct BandVertex {
    float x, y, z;
    uint rgba;
    float u, v;
    uint light;
};
struct BandTile {
    int3 origin;
};
kernel void tile_origins(device const Wide *radii, device const RayBearing *bearings, constant Camera &cam, constant Band &b, device BandTile *tiles,
                         uint i [[thread_position_in_grid]]) {
    int2 p = terrain_xz(radii, bearings, cam, b, b.first + (i / b.tiles) * 16 + 8, min((i % b.tiles) * 32 + 16, b.columns)) & ~15;
    tiles[i].origin = int3(p.x, 64, p.y);
}
kernel void band_geometry(device const Wide *radii, device const RayBearing *bearings, constant Camera &cam, constant Band &b, device const uchar *active,
                          device const int4 *attrs, device const float4 *atlas, device const BandTile *tiles, device BandVertex *vertices,
                          device packed_float3 *positions, constant float4 *eyeParts, uint i [[thread_position_in_grid]]) {
    uint tile = i / 512, cell = i % 512, r = (tile / b.tiles) * 16 + cell / 32, c = (tile % b.tiles) * 32 + cell % 32;
    if (c >= b.columns || !active[r * b.columns + c]) {
        for (uint k = 0; k < 6; ++k)
            positions[i * 6 + k] = packed_float3(0, 0, 0);
        return;
    }
    uint stride = b.columns + 1, origin = r * stride + c;
    int4 mat = attrs[origin];
    float4 uv = atlas[mat.y];
    int3 o = tiles[tile].origin;
    // Winding and atlas interpolation match the far field renderer.
    const uint corners[6] = {0, 3, 2, 2, 1, 0};
    for (uint j = 0; j < 6; j++) {
        uint k = corners[j], dz = k >= 2, dx = k == 1 || k == 2;
        RayBearing a = bearings[c + dx];
        Wide d = cold_radius(radii[b.first + r + dz], a, b);
        float3 pos = float3(float(polar_coord(d, a.sine, cam.eye.x) - Wide(o.x)), float(attrs[origin + dz * stride + dx].x - o.y),
                            float(polar_coord(d, a.cosine, cam.eye.z) - Wide(o.z)));
        vertices[i * 6 + j] = {pos.x,    pos.y, pos.z, uint(mat.z), uv.x + (uv.z - uv.x) * (dx ? .97f : .03f), uv.y + (uv.w - uv.y) * (dz ? .97f : .03f),
                               0xf00000u};
        int3 block = int3(eyeParts[0].xyz);
        positions[i * 6 + j] = packed_float3((pos + float3(o - block)) + eyeParts[1].xyz);
    }
}
kernel void tile_counts(device const uint *keep, device uint *counts, uint tile [[thread_position_in_grid]]) {
    uint n = 0;
    for (uint t = 0; t < 1024; t++)
        n += keep[tile * 1024 + t];
    counts[tile] = 3 * n;
}
kernel void tile_vertices(device const uint *keep, device const uint *offsets, device const BandVertex *input, device BandVertex *output,
                          device const BandTile *tiles, device TileDraw *draws, uint tile [[thread_position_in_grid]]) {
    uint start = offsets[tile], at = start;
    for (uint t = tile * 1024; t < (tile + 1) * 1024; t++)
        if (keep[t]) {
            for (uint k = 0; k < 3; k++)
                output[at++] = input[3 * t + k];
        }
    int3 o = tiles[tile].origin;
    draws[tile] = {o.x, o.y, o.z, int(start), int(at - start)};
}
