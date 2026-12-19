kernel void grove_model_probe(device uchar *occupancy, device const LocalBlockQuad *templates, device const uint *ranges, device const uchar *pairFaces, device uint *counts, device const uint *offsets, device LocalBlockQuad *faces, constant uint2 &params, uint i [[thread_position_in_grid]]) {
    uint sample = i / 1296, j = i % 1296;
    device uchar *blocks = occupancy + 1296 * sample;
    int3 p = int3(j % 9, j / 81, (j / 9) % 9);
    uint state = blocks[j];
    if (!state) {
        counts[i] = 0;
        return;
    }
    uchar neighbors[6];
    for (int k = 0; k < 6; k++) {
        int3 n = p + side_offset[k];
        neighbors[k] = all(n >= 0) && all(n < int3(9, 16, 9)) ? blocks[(n.y * 9 + n.z) * 9 + n.x] : 0;
    }
    uint n = 0;
    for (uint k = ranges[state]; k < ranges[state + 1]; k++)
        if (model_face_visible(state, templates[k].cull, neighbors, pairFaces, params.y)) {
            if (params.x)
                faces[offsets[i] + n] = place_model_quad(templates[k], p);
            n++;
        }
    counts[i] = n;
}
// Controlled snow state used only to exercise the eight stock models. The
// world-level snow decision needs heightmap, climate, block light and support.
kernel void fixture_snow(device uchar *occupancy, uint i [[thread_position_in_grid]]) {
    uint sample = i / 81, column = i % 81;
    device uchar *p = occupancy + 1296 * sample + column;
    for (int y = 14; y >= 0; y--)
        if (p[y * 81]) {
            p[(y + 1) * 81] = uchar(3 + (sample / 3) % 8);
            break;
        }
}
kernel void face_offsets(device const uint *counts, device uint *offsets, constant uint &n, uint i [[thread_position_in_grid]]) {
    if (i)
        return;
    uint s = 0;
    for (uint k = 0; k < n; k++) {
        offsets[k] = s;
        s += counts[k];
    }
    offsets[n] = s;
}
