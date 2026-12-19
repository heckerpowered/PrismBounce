#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <limits>
#include <span>
#include <stdexcept>
#include <string>
#include <vector>

namespace terrain {
namespace fs = std::filesystem;
using std::vector;
using std::string;
using std::uint32_t;
using std::int32_t;
using std::runtime_error;

template<class T>
vector<T> readFile(const fs::path &file) {
    std::ifstream input(file, std::ios::binary | std::ios::ate);
    if (!input || input.tellg() <= 0 || size_t(input.tellg()) % sizeof(T)) throw runtime_error("Invalid input " + file.string());
    vector<T> data(size_t(input.tellg()) / sizeof(T));
    input.seekg(0);
    input.read(reinterpret_cast<char *>(data.data()), data.size() * sizeof(T));
    if (!input) throw runtime_error("Incomplete input " + file.string());
    return data;
}

template<class T>
void writeFile(const fs::path &file, const vector<T> &data) {
    std::ofstream output(file, std::ios::binary);
    output.write(reinterpret_cast<const char *>(data.data()), data.size() * sizeof(T));
    output.close();
    if (!output) throw runtime_error("Failed to write " + file.string());
}

struct Vertex {
    float position[3];
    uint32_t rgba;
    float uv[2];
    uint32_t light;
};

struct Section {
    int32_t xyz[3];
    float visibility;
};

enum Layer : uint32_t { Solid, Cutout, Translucent, ForegroundFluid, Horizon };

struct Range {
    int32_t xyz[3];
    Layer layer;
    uint32_t count, first;
};

struct Draw {
    uint32_t layer, firstIndex, indices, firstVertex, firstId, transform;
};

static_assert(sizeof(Vertex) == 28 && sizeof(Range) == 24 && sizeof(Section) == 16 && sizeof(Draw) == 24);

struct Camera {
    Section anchor;
    float offset[3];

    // The Mac GL backend can fold both uniform terms before adding Position.
    // A fractional plant vertex near a power of two may lose an extra bit if
    // the section shift is rounded separately. Preserve the value actually
    // presented to the transform. Framebuffer certification remains required.
    Vertex relative(Vertex v, const int32_t *origin) const {
        for (int j = 0; j < 3; ++j) {
            float delta = float(origin[j] - anchor.xyz[j]);
            float target = v.position[j] + (delta + offset[j]);
            float moved = v.position[j] + delta;
            v.position[j] = moved + offset[j] == target ? moved : target - offset[j];
        }
        return v;
    }
};

struct Geometry {
    vector<Vertex> vertices;
    vector<uint32_t> indices;
    vector<Section> transforms;
    vector<Draw> draws;

    static Geometry load(const fs::path &dir) {
        Geometry g;
        g.transforms = readFile<Section>(dir / "sections.bin");
        if (fs::file_size(dir / "draws.bin") == 0) {
            if (fs::file_size(dir / "vertices.bin") || fs::file_size(dir / "indices.bin")) throw runtime_error("Missing draw commands");
            return g;
        }
        g.vertices = readFile<Vertex>(dir / "vertices.bin");
        g.indices = readFile<uint32_t>(dir / "indices.bin");
        g.draws = readFile<Draw>(dir / "draws.bin");
        size_t offset = 0;
        for (auto &d : g.draws) {
            if ((d.layer > Translucent && d.layer != Horizon) || d.transform >= g.transforms.size() || d.firstIndex != offset || !d.indices || d.indices % 3 || d.indices > uint32_t(INT32_MAX) || d.firstVertex > uint32_t(INT32_MAX) || d.indices > g.indices.size() - offset) throw runtime_error("Invalid compact draw command");
            for (size_t k = offset; k < offset + d.indices; ++k)
                if (size_t(g.indices[k]) + d.firstVertex >= g.vertices.size()) throw runtime_error("Invalid compact vertex index");
            offset += d.indices;
        }
        if (offset != g.indices.size()) throw runtime_error("Stray compact indices");
        return g;
    }

    void save(const fs::path &dir) const {
        if (!fs::create_directory(dir)) throw runtime_error("Expected new output directory");
        writeFile(dir / "vertices.bin", vertices);
        writeFile(dir / "indices.bin", indices);
        writeFile(dir / "sections.bin", transforms);
        writeFile(dir / "draws.bin", draws);
    }
};

// Additional opaque pages can use individual triangles, with independent
// section origins and no artificial matching half. The PBC1 stream stores
// one range table followed by packed vertices for each ordered radial band.
struct TrianglePages {
    struct Part { int32_t xyz[3]; uint32_t first, count; };
    static_assert(sizeof(Part) == 20);
    Geometry source;
    uint32_t firstId;

    explicit TrianglePages(uint32_t opaqueCount) : firstId(opaqueCount + 1) {}

    void append(std::span<const Part> ranges, std::span<const Vertex> vertices) {
        auto &out = source;
        if (vertices.size() + out.vertices.size() > INT32_MAX) throw runtime_error("Too many outer terrain vertices");
        size_t offset = 0;
        for (auto &r : ranges) {
            if (!r.count) continue;
            if (r.first != offset || r.count % 3 || r.count > vertices.size() - offset) throw runtime_error("Invalid terrain band range");
            auto start = uint32_t(out.indices.size());
            out.draws.push_back({Horizon, start, r.count, 0, firstId + start / 3, uint32_t(out.transforms.size())});
            out.transforms.push_back({{r.xyz[0],r.xyz[1],r.xyz[2]},1});
            for (uint32_t n = 0; n < r.count; ++n) out.indices.push_back(start + n);
            offset += r.count;
        }
        if (offset != vertices.size()) throw runtime_error("Unaddressed terrain band vertices");
        out.vertices.insert(out.vertices.end(), vertices.begin(), vertices.end());
    }

    void read(const fs::path &path) {
        auto bytes = readFile<uint32_t>(path);
        auto size = bytes.size() * sizeof(uint32_t);
        if (size < 8 || memcmp(bytes.data(), "PBC1", 4)) throw runtime_error("Invalid outer geometry header");
        size_t offset = 8;
        for (uint32_t i = 0; i < bytes[1]; ++i) {
            if (size - offset < 8) throw runtime_error("Missing terrain band length");
            auto nr = bytes[offset/4], nv = bytes[offset/4+1];
            offset += 8;
            if (nr % sizeof(Part) || nv % sizeof(Vertex) || size - offset < size_t(nr) + nv) throw runtime_error("Invalid band payload");
            vector<Part> parts(nr / sizeof(Part));
            vector<Vertex> vertices(nv / sizeof(Vertex));
            if (nr) memcpy(parts.data(), bytes.data() + offset / 4, nr);
            if (nv) memcpy(vertices.data(), bytes.data() + (offset + nr) / 4, nv);
            append(parts, vertices);
            offset += size_t(nr) + nv;
        }
        if (offset != size) throw runtime_error("Trailing outer terrain payload");
    }

    uint32_t triangles() const { return uint32_t(source.indices.size()/3); }

    void retain(Geometry &out, const Camera &camera, uint32_t id) const {
        if (id < firstId || id - firstId >= triangles()) throw runtime_error("Invalid outer triangle");
        auto next = std::upper_bound(source.draws.begin(),source.draws.end(),id,[](uint32_t i,const Draw &d){ return i < d.firstId; });
        auto &origin = source.transforms[std::prev(next)->transform];
        auto start = size_t(id - firstId) * 3;
        for (uint32_t k = 0; k < 3; ++k) {
            out.indices.push_back(uint32_t(out.vertices.size()));
            out.vertices.push_back(camera.relative(source.vertices[start + k], origin.xyz));
        }
    }
};

// IDs are one-based in source order. Two consecutive IDs name one quad.
// The opaque stream is followed by sorted far and live translucent quads.
struct Scene {
private:
    vector<Range> storedRanges;
    vector<Vertex> storedVertices;
public:
    std::span<const Range> ranges;
    std::span<const Vertex> vertices;
    uint32_t opaqueCount = 0, liveCount = 0;

    Scene(const Scene &) = delete;
    Scene &operator=(const Scene &) = delete;
    explicit Scene(const fs::path &directory) : storedRanges(readFile<Range>(directory / "source.tbl")), storedVertices(readFile<Vertex>(directory / "source.vbo")), ranges(storedRanges), vertices(storedVertices) { validate(); }

    // The generating Metal buffers outlive this view and every selection.
    Scene(std::span<const Range> commands, std::span<const Vertex> data) : ranges(commands), vertices(data) { validate(); }

private:
    void validate() {
        size_t offset = 0;
        Layer previous = Solid;
        if (vertices.size() > std::numeric_limits<int32_t>::max()) throw runtime_error("Split this source into smaller ordered pages");
        for (const auto &r : ranges) {
            if (r.layer > ForegroundFluid || (r.layer < Translucent && r.layer < previous) || r.first != offset || !r.count)
                throw runtime_error("Invalid source range");
            offset += r.count;
            if (r.layer < Translucent) opaqueCount += r.count * 2;
            if (r.layer == ForegroundFluid) liveCount += r.count * 2;
            previous = r.layer;
        }
        if (4 * offset != vertices.size()) throw runtime_error("Incomplete source stream");
    }

public:
    uint32_t triangles() const { return uint32_t(vertices.size() / 2); }

    const Range &range(uint32_t id) const {
        if (!id || id > triangles()) throw runtime_error("Hit outside source stream");
        uint32_t q = (id - 1) >> 1;
        auto end = std::upper_bound(ranges.begin(), ranges.end(), q, [](uint32_t i, const Range &r) { return i < r.first; });
        return *std::prev(end);
    }
};

struct Frame {
    vector<uint32_t> rgba, depth, ids;
};

struct Errors {
    size_t color = 0, depth = 0;

    Errors(const Frame &a, const Frame &b) {
        auto n = a.rgba.size();
        if (!n || a.depth.size() != n || b.rgba.size() != n || b.depth.size() != n)
            throw runtime_error("Incompatible captures");
        for (size_t i = 0; i < n; ++i) {
            color += a.rgba[i] != b.rgba[i];
            depth += a.depth[i] != b.depth[i];
        }
    }
    bool exact() const { return !color && !depth; }
};

inline void uniqueIds(vector<uint32_t> &ids) {
    std::sort(ids.begin(), ids.end());
    ids.erase(std::unique(ids.begin(), ids.end()), ids.end());
}

struct Coverage {
    vector<uint32_t> winners;
    vector<uint32_t> mandatory;

    Coverage(const Frame &last, uint32_t count) {
        if (last.ids.size() != last.depth.size()) throw runtime_error("Missing opaque hit feedback");
        for (uint32_t id : last.ids) {
            if (id > count) throw runtime_error("Invalid sample ID");
            if (id) winners.push_back(id);
        }
        uniqueIds(winners);
    }

    Coverage(const Frame &last, const Frame &first, std::span<const uint32_t> live, uint32_t count) : Coverage(last,count) {
        recordStrict(last,first,live,count);
    }

    // Reversed depth. GREATER keeps the first fragment reaching the maximum,
    // GEQUAL keeps the last. A common winner strictly in front of the live
    // depth must be retained if source fragments and coverage are invariant.
    void recordStrict(const Frame &last, const Frame &first, std::span<const uint32_t> live, uint32_t count) {
        mandatory.clear();
        if (last.ids.size() != live.size() || first.ids.size() != live.size() || last.depth.size() != live.size() || first.depth.size() != live.size())
            throw runtime_error("Incomplete depth witnesses");
        for (size_t i = 0; i < live.size(); ++i) {
            if (last.depth[i] != first.depth[i]) throw runtime_error("Changing depth ties changed the maximum");
            uint32_t id = last.ids[i];
            if (id > count || first.ids[i] > count) throw runtime_error("Invalid sample ID");
            if (!id) continue;
            if (id == first.ids[i] && std::bit_cast<float>(last.depth[i]) > std::bit_cast<float>(live[i])) mandatory.push_back(id);
        }
        uniqueIds(mandatory);
    }
};

struct SurfaceSelection {
    vector<uint32_t> paired;
    vector<uint32_t> singles;
    vector<uint32_t> water; // One-based IDs, including both halves of every live quad.

    bool restoreFluidPairs() {
        size_t before = water.size();
        for (size_t i = 0; i < before; ++i) water.push_back(((water[i] - 1) ^ 1u) + 1);
        uniqueIds(water);
        return water.size() != before;
    }

    // Preserve a complete textured quad when a triangle in isolation changes
    // interpolation. Only IDs are retained. No color or depth enters a vertex.
    void select(const Coverage &coverage, const Frame &target, const Frame &isolated, uint32_t quadTriangles) {
        for (size_t i = 0; i < target.ids.size(); ++i) {
            if (target.rgba[i] == isolated.rgba[i] && target.depth[i] == isolated.depth[i]) continue;
            if (target.ids[i] && target.ids[i] <= quadTriangles) paired.push_back((target.ids[i] - 1) / 2);
        }
        uniqueIds(paired);
        singles.clear();
        for (auto id : coverage.winners) {
            if (!std::binary_search(paired.begin(), paired.end(), (id - 1) / 2)) singles.push_back(id);
        }
    }

    Geometry assemble(const Scene &scene, const Camera &camera, const TrianglePages &outer) const {
        Geometry out;
        out.transforms.push_back(camera.anchor);
        size_t count = paired.size() * 2 + singles.size() + water.size();
        out.vertices.reserve(count * 3);
        out.indices.reserve(count * 3);
        auto append = [&](Layer layer, const Range &range, uint32_t q, int half) {
            bool full = half < 0;
            auto first = uint32_t(out.vertices.size());
            uint32_t order[] = {0, 1, 2, 2, 3, 0};
            for (int k = 0; k < (full ? 4 : 3); ++k) {
                uint32_t corner = full ? uint32_t(k) : order[k + 3 * half];
                out.vertices.push_back(camera.relative(scene.vertices[q * 4 + corner], range.xyz));
            }
            for (int k = 0; k < (full ? 6 : 3); ++k) out.indices.push_back(first + (full ? order[k] : k));
        };
        auto finish = [&](uint32_t first, Layer layer) {
            uint32_t size = uint32_t(out.indices.size()) - first;
            if (size) out.draws.push_back({layer, first, size, 0, 0, 0});
        };
        auto pairs = paired.begin(), triangles = singles.begin();
        for (Layer layer : {Solid, Cutout}) {
            auto start = uint32_t(out.indices.size());
            while (pairs != paired.end()) {
                auto &r = scene.range(2 * *pairs + 1);
                if (r.layer != layer) break;
                append(layer, r, *pairs++, -1);
            }
            finish(start, layer);
            start = uint32_t(out.indices.size());
            while (triangles != singles.end() && *triangles <= scene.opaqueCount) {
                auto &r = scene.range(*triangles);
                if (r.layer != layer) break;
                uint32_t id = *triangles++ - 1;
                append(layer, r, id / 2, id & 1);
            }
            finish(start, layer);
        }
        if (pairs != paired.end()) throw runtime_error("Invalid opaque selection");
        uint32_t start = uint32_t(out.indices.size());
        while (triangles != singles.end()) outer.retain(out, camera, *triangles++);
        finish(start, Horizon);
        start = uint32_t(out.indices.size());
        for (auto id = water.begin(); id != water.end();) {
            auto &r = scene.range(*id);
            if (r.layer < Translucent) throw runtime_error("Invalid fluid selection");
            uint32_t index = *id++ - 1;
            bool full = !(index & 1) && id != water.end() && *id == index + 2;
            if (full) ++id;
            append(Translucent, r, index / 2, full ? -1 : int(index & 1));
        }
        finish(start, Translucent);
        return out;
    }
};
} // namespace terrain
