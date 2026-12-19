// Immutable records exported from the active Java resource pack. Coordinates and
// atlas UVs are stored as their original float bits. Keep quads with no cull
// direction (including the inset faces of partial snow layers) unconditionally.
struct LocalBlockQuad {
    int state, cull, face, layer, tint;
    uint attributes[4][5];
};
static_assert(sizeof(LocalBlockQuad) == 100, "stock quad record size");
constant int3 side_offset[] = {{0, -1, 0}, {0, 1, 0}, {0, 0, -1}, {0, 0, 1}, {-1, 0, 0}, {1, 0, 0}};

inline LocalBlockQuad place_model_quad(device const LocalBlockQuad &local, int3 pos) {
    LocalBlockQuad face = local;
    for (uint k = 0; k < 4; k++)
        for (uint a = 0; a < 3; a++)
            face.attributes[k][a] = as_type<uint>(float(pos[a]) + as_type<float>(local.attributes[k][a]));
    return face;
}

inline bool model_face_visible(int state, int cull, thread const uchar *neighbors, device const uchar *pairFaces, uint stateCount) {
    return cull < 0 || pairFaces[(uint(state) * stateCount + neighbors[cull]) * 6 + cull] != 0;
}
