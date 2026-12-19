// Minecraft 26.3 WorldgenRandom draws the upper bits of xoroshiro128++
// through BitRandomSource. This stream differs from the aquifer's bounded RNG.
struct DecorationRandom {
    Rng source;
    explicit DecorationRandom(ulong seed) : source(mix_seed(seed ^ 0x6a09e667f3bcc909ul), mix_seed((seed ^ 0x6a09e667f3bcc909ul) + 0x9e3779b97f4a7c15ul)) {}
    uint bits(uint n) { return uint(source.next() >> (64 - n)); }
    ulong javaLong() {
        uint hi = bits(32);
        int lo = as_type<int>(bits(32));
        return (ulong(hi) << 32) + ulong(long(lo));
    }
    uint below(uint n) {
        uint x = bits(31);
        if ((n & (n - 1)) == 0)
            return uint((ulong(n) * x) >> 31);
        while (x - x % n + (n - 1) >= 0x80000000u)
            x = bits(31);
        return x % n;
    }
};

inline DecorationRandom grove_stream(ulong seed, int2 chunk, uint step, uint feature) {
    DecorationRandom base(seed);
    ulong mx = base.javaLong() | 1ul;
    ulong mz = base.javaLong() | 1ul;
    ulong decoration = (ulong(long(chunk.x) * 16) * mx + ulong(long(chunk.y) * 16) * mz) ^ seed;
    return DecorationRandom(decoration + ulong(feature + 10000 * step));
}

struct ConiferSize {
    int height, foliageHeight, radius;
    bool pine;
};

// Call after the water/biome placement filters, before the selected tree's
// substrate predicate. A failed predicate consumes only this selector draw.
inline bool select_grove_pine(thread DecorationRandom &rng) {
    return float(rng.bits(24)) * 0x1p-24f < 0.33333334f;
}

// Vanilla samples the size before checking trunk clearance. A failed clearance
// check consumes these draws, but none of the subsequent crown draws.
inline ConiferSize size_grove_tree(thread DecorationRandom &rng, bool pine) {
    int h = (pine ? 6 : 5) + int(rng.below(pine ? 5 : 3));
    h += int(rng.below(pine ? 1 : 2));
    int foliage = pine ? 3 + int(rng.below(2)) : max(4, h - 1 - int(rng.below(2)));
    int radius = pine ? 1 + int(rng.below(h - foliage + 1)) : 2 + int(rng.below(2));
    return {h, foliage, radius, pine};
}

struct ConiferCrown {
    int height;
    short radius[16];
};

inline ConiferCrown grow_grove_tree(thread DecorationRandom &rng, ConiferSize s) {
    ConiferCrown tree;
    tree.height = s.height;
    for (uint i = 0; i < 16; i++)
        tree.radius[i] = -1;
    if (s.pine) {
        int r = 0;
        for (int y = 1; y >= 1 - s.foliageHeight; y--) {
            tree.radius[s.height + y] = short(r);
            if (r >= 1 && y == 2 - s.foliageHeight)
                r--;
            else
                r = min(r + 1, s.radius);
        }
    } else {
        int offset = int(rng.below(3)), r = int(rng.below(2)), cap = 1, reset = 0;
        for (int y = offset; y >= -s.foliageHeight; y--) {
            tree.radius[s.height + y] = short(r);
            if (r < cap)
                r++;
            else {
                r = reset;
                reset = 1;
                cap = min(cap + 1, s.radius);
            }
        }
    }
    return tree;
}

// Local contribution before interactions with other features. Units are
// blocks relative to the trunk base. 0 = air, 1 = trunk, 2 = spruce leaves.
inline uchar grove_tree_block(thread const ConiferCrown &tree, int3 p) {
    if (p.y < 0 || p.y >= 16)
        return 0;
    if (p.x == 0 && p.z == 0 && p.y < tree.height)
        return 1;
    int r = tree.radius[p.y];
    int2 d = abs(p.xz);
    return max(d.x, d.y) <= r && !(r > 0 && min(d.x, d.y) == r) ? 2 : 0;
}
