// GPU inputs and draw buffers use the 28-byte Minecraft terrain vertex layout.
// Static patch and camera data are uploaded once for the locked view.
struct TerrainVertex {
    uint w[7];
};
struct TerrainTriangle {
    packed_int3 origin;
    uint layer;
    TerrainVertex v[3];
};
struct FinishView {
    int4 block;
    float4 cameraOffset;
    int4 anchor;
};
struct NativeRange {
    packed_int3 origin;
    uint layer, firstTriangle, count, firstVertex, firstIndex;
};
struct DrawInfo {
    uint count, instances, firstIndex;
    int baseVertex;
    uint firstInstance, vertexCount;
    packed_int3 origin;
    uint failed;
};
struct SortEntry {
    ulong distance;
    uint id, index;
};

inline ulong section_distance(int3 origin, constant FinishView &view) {
    // Half-block eye coordinates are exact for this camera's section ordering.
    long3 d = 2 * long3(origin + 8 - view.block.xyz) + long3(round(2.f * view.cameraOffset.xyz));
    // Eye Y lies just below the integral half-block used above. On exact
    // ties the higher section is farther away. Section origins are in [-64,320].
    return (ulong(d.x * d.x + d.y * d.y + d.z * d.z) << 10) | uint(origin.y + 64);
}
inline bool precedes(SortEntry a, SortEntry b) { return a.distance < b.distance || (a.distance == b.distance && a.id < b.id); }
kernel void quad_keys(device const Quad *quads, device SortEntry *keys, constant uint &count, constant FinishView &view, uint i [[thread_position_in_grid]]) {
    SortEntry e = {~0ul, ~0u, ~0u};
    if (i < count) {
        device const Quad &q = quads[i];
        uint row = q.id / 1536, col = q.id % 1536;
        uint tileOrder = (row / 32 * 48 + col / 32) * 1024 + (row % 32) * 32 + col % 32;
        e = {section_distance(int3(q.ox, 64, q.oz), view), tileOrder, i};
    }
    keys[i] = e;
}
kernel void order_entries(device SortEntry *keys, constant uint2 &stride, uint i [[thread_position_in_grid]]) {
    uint other = i ^ stride.y;
    if (i >= other)
        return;
    SortEntry a = keys[i], b = keys[other];
    bool ascending = (i & stride.x) == 0;
    if (ascending ? precedes(b, a) : precedes(a, b)) {
        keys[i] = b;
        keys[other] = a;
    }
}
inline TerrainTriangle source_triangle(device const Quad *quads, device const SortEntry *order, uint i) {
    device const Quad &q = quads[order[i / 2].index];
    TerrainTriangle t;
    t.origin = packed_int3(q.ox, 64, q.oz);
    t.layer = 0;
    uint3 corners = (i & 1) ? uint3(2, 1, 0) : uint3(0, 3, 2);
    for (uint a = 0; a < 3; ++a)
        for (uint k = 0; k < 7; ++k)
            t.v[a].w[k] = q.verts[7 * corners[a] + k];
    return t;
}
inline float3 local_position(thread const TerrainVertex &v) { return as_type<float3>(uint3(v.w[0], v.w[1], v.w[2])); }
kernel void flag_seams(device const Quad *quads, device const SortEntry *order, device const int4 *boxes, constant uint &count, device uint *flag, uint i [[thread_position_in_grid]]) {
    TerrainTriangle tri = source_triangle(quads, order, i);
    float2 a = local_position(tri.v[0]).xz, b = local_position(tri.v[1]).xz, c = local_position(tri.v[2]).xz;
    float2 lo = min(a, min(b, c)), hi = max(a, max(b, c));
    int2 o = int2(tri.origin.x, tri.origin.z);
    flag[i] = 0;
    for (uint j = 0; j < count; ++j) {
        int4 box = boxes[j] - int4(o, o);
        if (all(lo < float2(box.zw)) && all(hi > float2(box.xy))) {
            flag[i] = 1;
            break;
        }
    }
}
// Only sparse counts are scanned here (about 24k during the fixed-view run).
kernel void exclusive_offsets(device const uint *counts, device uint *offsets, constant uint &n, uint i [[thread_position_in_grid]]) {
    if (i)
        return;
    uint sum = 0;
    for (uint j = 0; j < n; ++j) {
        offsets[j] = sum;
        sum += counts[j];
    }
    offsets[n] = sum;
}
struct ClipPoint {
    Wide x, y, z, u, v;
};
struct Polygon {
    uint source, n;
    ClipPoint points[8];
};
inline ClipPoint as_point(thread const TerrainVertex &v) {
    return {Wide(as_type<float>(v.w[0])), Wide(as_type<float>(v.w[1])), Wide(as_type<float>(v.w[2])), Wide(as_type<float>(v.w[4])), Wide(as_type<float>(v.w[5]))};
}
kernel void gather_seams(device const Quad *quads, device const SortEntry *order, device const uint *flag, device const uint *offsets, device Polygon *polygons, uint i [[thread_position_in_grid]]) {
    if (!flag[i])
        return;
    TerrainTriangle tri = source_triangle(quads, order, i);
    device Polygon &p = polygons[offsets[i]];
    p.source = i;
    p.n = 3;
    for (uint j = 0; j < 3; ++j)
        p.points[j] = as_point(tri.v[j]);
}
inline void cut_plane(thread const Polygon &p, thread Polygon &next, bool zAxis, Wide edge, bool positive) {
    next.n = 0;
    next.source = p.source;
    for (uint j = 0; j < p.n; ++j) {
        ClipPoint a = p.points[j], b = p.points[(j + 1) % p.n];
        Wide da = (zAxis ? a.z : a.x) - edge, db = (zAxis ? b.z : b.x) - edge;
        if (!positive) {
            da = -da;
            db = -db;
        }
        if (da >= Wide(0.f))
            next.points[next.n++] = a;
        if ((da < Wide(0.f) && Wide(0.f) < db) || (db < Wide(0.f) && Wide(0.f) < da)) {
            Wide f = da / (da - db);
            ClipPoint v = {a.x + (b.x - a.x) * f, a.y + (b.y - a.y) * f, a.z + (b.z - a.z) * f, a.u + (b.u - a.u) * f, a.v + (b.v - a.v) * f};
            if (zAxis)
                v.z = edge;
            else
                v.x = edge;
            next.points[next.n++] = v;
        }
    }
}
inline bool has_area(thread const Polygon &p) {
    if (p.n < 3)
        return false;
    Wide sum(0.f);
    for (uint i = 1; i + 1 < p.n; ++i) {
        ClipPoint a = p.points[0], b = p.points[i], c = p.points[i + 1];
        sum = sum + (b.x - a.x) * (c.z - a.z) - (b.z - a.z) * (c.x - a.x);
    }
    return sum.hi != 0.f || sum.lo != 0.f;
}
// A surviving polygon is an input triangle intersected with axis-aligned
// half-planes. It has at most seven sides irrespective of the number of boxes.
kernel void subtract_box(device const Polygon *input, device Polygon *output, device const uint *offsets, device uint *counts, device const Quad *quads, device const SortEntry *order, constant int4 &box, constant uint &writing, uint i [[thread_position_in_grid]]) {
    Polygon original = input[i], inside = original, piece;
    device const Quad &q = quads[order[original.source / 2].index];
    int4 bounds = box - int4(q.ox, q.oz, q.ox, q.oz);
    uint n = 0;
    // Count first. If the box does not intersect the polygon, preserve its
    // topology exactly and discard any provisional exterior fragments.
    for (uint plane = 0; plane < 4; ++plane) {
        bool z = plane >= 2, positive = (plane % 2) == 0;
        Wide edge(bounds[(plane % 2) * 2 + plane / 2]);
        cut_plane(inside, piece, z, edge, positive);
        if (!has_area(piece)) {
            if (writing)
                output[offsets[i]] = original;
            counts[i] = 1;
            return;
        }
        inside = piece;
    }
    inside = original;
    for (uint plane = 0; plane < 4; ++plane) {
        bool z = plane >= 2, positive = (plane % 2) == 0;
        Wide edge(bounds[(plane % 2) * 2 + plane / 2]);
        cut_plane(inside, piece, z, edge, !positive);
        if (has_area(piece)) {
            if (writing)
                output[offsets[i] + n] = piece;
            ++n;
        }
        cut_plane(inside, piece, z, edge, positive);
        inside = piece;
    }
    counts[i] = n;
}
kernel void original_counts(device const uint *seam, device uint *counts, uint i [[thread_position_in_grid]]) { counts[i] = 1 - seam[i]; }
kernel void fan_offsets(device const Polygon *p, device uint *counts, device uint *localOffsets, constant uint &n, uint i [[thread_position_in_grid]]) {
    if (i)
        return;
    for (uint j = 0; j < n; ++j) {
        uint src = p[j].source;
        localOffsets[j] = counts[src];
        counts[src] += p[j].n - 2;
    }
}
inline void write_triangle(thread const TerrainTriangle &t, uint id, device TerrainTriangle *tris, device packed_float3 *positions, constant FinishView &view) {
    tris[id] = t;
    float3 offset = float3(int3(t.origin) - view.block.xyz);
    for (uint k = 0; k < 3; ++k)
        positions[id * 3 + k] = packed_float3((local_position(t.v[k]) + offset) + view.cameraOffset.xyz);
}
kernel void emit_uncut(device const Quad *quads, device const SortEntry *order, device const uint *seam, device const uint *offsets, device TerrainTriangle *tris, device packed_float3 *positions, constant FinishView &view, uint i [[thread_position_in_grid]]) {
    if (!seam[i])
        write_triangle(source_triangle(quads, order, i), offsets[i], tris, positions, view);
}
inline TerrainVertex as_vertex(ClipPoint p, TerrainVertex original) {
    original.w[0] = as_type<uint>(float(p.x));
    original.w[1] = as_type<uint>(float(p.y));
    original.w[2] = as_type<uint>(float(p.z));
    original.w[4] = as_type<uint>(float(p.u));
    original.w[5] = as_type<uint>(float(p.v));
    return original;
}
kernel void emit_clipped(device const Quad *quads, device const SortEntry *order, device const Polygon *polygons, device const uint *offsets, device const uint *fan, device TerrainTriangle *tris, device packed_float3 *positions, constant FinishView &view, uint i [[thread_position_in_grid]]) {
    Polygon p = polygons[i];
    TerrainTriangle t = source_triangle(quads, order, p.source);
    TerrainVertex original = t.v[0];
    t.v[0] = as_vertex(p.points[0], original);
    for (uint j = 1; j + 1 < p.n; ++j) {
        t.v[1] = as_vertex(p.points[j], original);
        t.v[2] = as_vertex(p.points[j + 1], original);
        write_triangle(t, offsets[p.source] + fan[i] + j - 1, tris, positions, view);
    }
}
kernel void mark_samples(device const uint *hits, device atomic_uint *keep, constant uint &n, uint i [[thread_position_in_grid]]) {
    uint id = hits[i];
    if (id > 0 && id <= n)
        atomic_store_explicit(keep + id - 1, 1u, memory_order_relaxed);
}
kernel void native_triangles(device const NativeRange *ranges, device const TerrainVertex *verts, device const uint *ix, device TerrainTriangle *tris, constant uint2 &layout, uint i [[thread_position_in_grid]]) {
    uint r = 0;
    while (r + 1 < layout.y && ranges[r + 1].firstTriangle <= i)
        ++r;
    NativeRange s = ranges[r];
    TerrainTriangle t;
    t.origin = s.origin;
    t.layer = s.layer;
    for (uint j = 0; j < 3; ++j)
        t.v[j] = verts[s.firstVertex + ix[s.firstIndex + (i - s.firstTriangle) * 3 + j]];
    tris[layout.x + i] = t;
}
kernel void winner_keys(device const TerrainTriangle *tris, device const uint *keep, device const uint *offsets, device SortEntry *out, constant uint2 &counts, constant FinishView &view, uint i [[thread_position_in_grid]]) {
    bool native = i >= counts.x;
    if (!native && !keep[i])
        return;
    uint dst = native ? offsets[counts.x] + i - counts.x : offsets[i];
    out[dst] = {section_distance(int3(tris[i].origin), view), i, i};
}
inline bool vertex_equal(thread const TerrainVertex &a, device const TerrainVertex &b) {
    for (uint i = 0; i < 7; ++i)
        if (a.w[i] != b.w[i])
            return false;
    return true;
}
// Only first-hit triangles reach this stage. Per-layer insertion order preserves
// depth ties, and the hash table shares vertices only when all 28 bytes match.
kernel void batch_winners(device const TerrainTriangle *tris, device const SortEntry *keys, device TerrainVertex *verts, device uint *indices, device uint *hash, device DrawInfo *draws, constant uint2 &sizes, constant FinishView &view, uint layer [[thread_position_in_grid]]) {
    uint capacity = 3 * sizes.x, base = layer * capacity, mask = sizes.y - 1;
    device uint *table = hash + layer * sizes.y;
    DrawInfo d = {};
    d.instances = 1;
    d.firstIndex = base;
    d.baseVertex = int(base);
    bool first = true, single = true;
    for (uint j = 0; j < sizes.x; ++j) {
        device const TerrainTriangle &t = tris[keys[j].index];
        if (t.layer != layer)
            continue;
        if (first) {
            d.origin = t.origin;
            first = false;
        } else if (any(int3(t.origin) != int3(d.origin)))
            single = false;
    }
    if (!single)
        d.origin = packed_int3(view.anchor.xyz);
    for (uint j = 0; j < sizes.x; ++j) {
        device const TerrainTriangle &t = tris[keys[j].index];
        if (t.layer != layer)
            continue;
        for (uint k = 0; k < 3; ++k) {
            TerrainVertex v = t.v[k];
            if (any(int3(t.origin) != int3(d.origin))) {
                float3 a = float3(int3(d.origin) - view.block.xyz);
                float3 rel = local_position(v) + float3(int3(t.origin) - view.block.xyz);
                float3 moved = rel - a;
                if (any(as_type<uint3>(moved + a) != as_type<uint3>(rel)))
                    d.failed = 1;
                v.w[0] = as_type<uint>(moved.x);
                v.w[1] = as_type<uint>(moved.y);
                v.w[2] = as_type<uint>(moved.z);
            }
            uint h = 2166136261u;
            for (uint a = 0; a < 7; ++a)
                h = (h ^ v.w[a]) * 16777619u;
            h &= mask;
            while (table[h] && !vertex_equal(v, verts[base + table[h] - 1]))
                h = (h + 1) & mask;
            if (!table[h]) {
                verts[base + d.vertexCount] = v;
                table[h] = ++d.vertexCount;
            }
            indices[base + d.count++] = table[h] - 1;
        }
    }
    draws[layer] = d;
}
static_assert(sizeof(Polygon) == 328 && sizeof(TerrainTriangle) == 100 && sizeof(DrawInfo) == 40 && sizeof(NativeRange) == 32, "Unexpected Metal buffer layout");
