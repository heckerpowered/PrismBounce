#include "visibility_gl.h"
#include <memory>
#include <filesystem>

struct DrawRange {
    uint32_t count, instances, firstIndex;
    int32_t baseVertex;
    uint32_t firstInstance, vertexCount;
    int32_t origin[3];
    uint32_t failed;
};
static_assert(sizeof(DrawRange) == 40);
struct Drawable {
    id<MTLBuffer> vertices, indices, ranges;
    uint32_t beforeClip{}, seamTriangles{}, afterClip{}, fieldWinners{}, nativeCount{};
    double clipMs{}, visibilityMs{}, batchMs{}, uploadMs{};
    void save(const char *path) const {
        const DrawRange *draws = (DrawRange *)ranges.contents;
        std::ofstream f(path, std::ios::binary);
        f.write("PXD1", 4);
        f.write((char *)draws, 2 * sizeof(DrawRange));
        for (int i = 0; i < 2; ++i) {
            const auto &d = draws[i];
            if (d.failed || d.baseVertex < 0 || (size_t(d.baseVertex) + d.vertexCount) * 28 > vertices.length || (size_t(d.firstIndex) + d.count) * 4 > indices.length)
                throw std::runtime_error("Invalid packed draw range");
            f.write((char *)vertices.contents + d.baseVertex * 28, size_t(d.vertexCount) * 28);
            f.write((char *)indices.contents + d.firstIndex * 4, size_t(d.count) * 4);
        }
        f.close();
        if (!f)
            throw std::runtime_error("Incomplete draw archive");
    }
};
struct DrawFinish {
    id<MTLDevice> gpu;
    id<MTLCommandQueue> queue;
    id<MTLBuffer> view, boxes, nativeRanges, nativeVertices, nativeIndices;
    uint32_t boxCount, nativeCount, nativeRangeCount;
    VisibilityRaster raster;
    NSDictionary<NSString *, id<MTLComputePipelineState>> *pipelines;
    id<MTLBuffer> buffer(size_t n, bool shared = false) {
        auto b = [gpu newBufferWithLength:std::max(n, size_t(4)) options:(shared ? MTLResourceStorageModeShared : MTLResourceStorageModePrivate)];
        if (!b)
            throw std::runtime_error("Cannot allocate GPU finishing buffer");
        return b;
    }
    template <typename T>
    id<MTLBuffer> constant(T v) { return [gpu newBufferWithBytes:&v length:sizeof(v) options:MTLResourceStorageModeShared]; }
    id<MTLBuffer> pair(uint32_t x, uint32_t y) { return constant(std::array<uint32_t, 2>{x, y}); }
    DrawFinish(id<MTLDevice> device, id<MTLCommandQueue> q, id<MTLLibrary> lib, NSString *folder, id<MTLBuffer> depth) : gpu(device), queue(q), view(load(device, [folder stringByAppendingPathComponent:@"finish-view.bin"])), raster(load(device, [folder stringByAppendingPathComponent:@"matrices.bin"]), depth) {
        auto input = [&](NSString *name, size_t stride, uint32_t &count) {
            NSData *d = [NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:name]];
            if (!d || d.length % stride)
                throw std::runtime_error(name.UTF8String);
            count = uint32_t(d.length / stride);
            return count ? [device newBufferWithBytes:d.bytes length:d.length options:MTLResourceStorageModeShared] : buffer(4, true);
        };
        boxes = input(@"boxes.bin", 16, boxCount);
        nativeRanges = input(@"native-ranges.bin", 32, nativeRangeCount);
        uint32_t verts;
        nativeVertices = input(@"native-vertices.bin", 28, verts);
        nativeIndices = input(@"native-indices.bin", 12, nativeCount);
        if (view.length != 48 || (!nativeCount) != (!nativeRangeCount))
            throw std::runtime_error("Invalid draw inputs");
        auto dict = [NSMutableDictionary new];
        for (NSString *name in @[ @"quad_keys", @"order_entries", @"flag_seams", @"exclusive_offsets", @"gather_seams", @"subtract_box", @"original_counts", @"fan_offsets", @"emit_clipped", @"emit_uncut", @"native_triangles", @"mark_samples", @"winner_keys", @"batch_winners" ]) {
            NSError *e = nil;
            auto fn = [lib newFunctionWithName:name];
            if (!fn)
                throw std::runtime_error(name.UTF8String);
            auto p = [device newComputePipelineStateWithFunction:fn error:&e];
            if (!p)
                throw std::runtime_error(e.localizedDescription.UTF8String);
            dict[name] = p;
        }
        pipelines = dict;
    }
    void run(id<MTLCommandBuffer> cmd, NSString *name, NSArray<id<MTLBuffer>> *b, uint32_t n) {
        if (n)
            dispatch(cmd, pipelines[name], b, n);
    }
    static uint32_t padded(uint32_t n) {
        uint32_t p = 1;
        while (p < n)
            p *= 2;
        return p;
    }
    void sort(id<MTLCommandBuffer> cmd, id<MTLBuffer> keys, uint32_t n) {
        for (uint32_t size = 2; size <= n; size *= 2)
            for (uint32_t gap = size / 2; gap; gap /= 2)
                run(cmd, @"order_entries", @[ keys, pair(size, gap) ], n);
    }
    id<MTLBuffer> scan(id<MTLCommandBuffer> cmd, id<MTLBuffer> counts, uint32_t n) {
        auto offsets = buffer((size_t(n) + 1) * 4, true);
        run(cmd, @"exclusive_offsets", @[ counts, offsets, constant(n) ], 1);
        return offsets;
    }
    uint32_t last(id<MTLBuffer> offsets) { return ((uint32_t *)offsets.contents)[offsets.length / 4 - 1]; }
    void fill(id<MTLCommandBuffer> cmd, id<MTLBuffer> b, uint8_t value) {
        auto enc = [cmd blitCommandEncoder];
        [enc fillBuffer:b range:NSMakeRange(0, b.length) value:value];
        [enc endEncoding];
    }
    Drawable process(id<MTLBuffer> quads, uint32_t count) {
        Drawable d;
        d.beforeClip = count * 2;
        d.nativeCount = nativeCount;
        auto start = Clock::now();
        uint32_t n = d.beforeClip, k = padded(count);
        auto cmd = [queue commandBuffer];
        auto order = buffer(k * 16ul);
        run(cmd, @"quad_keys", @[ quads, order, constant(count), view ], k);
        sort(cmd, order, k);
        auto seam = buffer(4ul * n);
        run(cmd, @"flag_seams", @[ quads, order, boxes, constant(boxCount), seam ], n);
        auto seamOffsets = scan(cmd, seam, n);
        checked(cmd);
        uint32_t polys = last(seamOffsets);
        d.seamTriangles = polys;
        auto polygons = buffer(328ul * polys);
        cmd = [queue commandBuffer];
        run(cmd, @"gather_seams", @[ quads, order, seam, seamOffsets, polygons ], n);
        for (uint32_t r = 0; r < boxCount && polys; ++r) {
            auto counts = buffer(polys * 4ul);
            std::array<int32_t, 4> box;
            std::memcpy(box.data(), (char *)boxes.contents + 16 * r, 16);
            auto rect = constant(box);
            run(cmd, @"subtract_box", @[ polygons, polygons, counts, counts, quads, order, rect, constant(0u) ], polys);
            auto offsets = scan(cmd, counts, polys);
            checked(cmd);
            uint32_t next = last(offsets);
            cmd = [queue commandBuffer];
            auto out = buffer(next * 328ul);
            run(cmd, @"subtract_box", @[ polygons, out, offsets, counts, quads, order, rect, constant(1u) ], polys);
            polys = next;
            polygons = out;
        }
        auto counts = buffer(n * 4ul), fan = buffer(polys * 4ul);
        run(cmd, @"original_counts", @[ seam, counts ], n);
        run(cmd, @"fan_offsets", @[ polygons, counts, fan, constant(polys) ], 1);
        auto triOffsets = scan(cmd, counts, n);
        checked(cmd);
        uint32_t field = last(triOffsets);
        d.afterClip = field;
        auto tris = buffer((field + nativeCount) * 100ul), pos = buffer(field * 36ul, true);
        cmd = [queue commandBuffer];
        run(cmd, @"emit_uncut", @[ quads, order, seam, triOffsets, tris, pos, view ], n);
        run(cmd, @"emit_clipped", @[ quads, order, polygons, triOffsets, fan, tris, pos, view ], polys);
        run(cmd, @"native_triangles", @[ nativeRanges, nativeVertices, nativeIndices, tris, pair(field, nativeRangeCount) ], nativeCount);
        checked(cmd);
        d.clipMs = seconds(start) * 1000;
        start = Clock::now();
        auto ids = buffer(17 * VisibilityRaster::samples * 4, true);
        raster.hits(pos, field, ids);
        cmd = [queue commandBuffer];
        auto keep = buffer(field * 4ul);
        fill(cmd, keep, 0);
        run(cmd, @"mark_samples", @[ ids, keep, constant(field) ], 17 * VisibilityRaster::samples);
        auto wins = scan(cmd, keep, field);
        checked(cmd);
        d.fieldWinners = last(wins);
        d.visibilityMs = seconds(start) * 1000;
        start = Clock::now();
        uint32_t num = d.fieldWinners + nativeCount, sortSize = padded(num);
        auto keys = buffer(sortSize * 16ul);
        cmd = [queue commandBuffer];
        fill(cmd, keys, 255);
        run(cmd, @"winner_keys", @[ tris, keep, wins, keys, pair(field, nativeCount), view ], field + nativeCount);
        sort(cmd, keys, sortSize);
        uint32_t hashSize = padded(6 * num + 1);
        auto hash = buffer(2ul * hashSize * 4);
        fill(cmd, hash, 0);
        d.vertices = buffer(6ul * num * 28, true);
        d.indices = buffer(6ul * num * 4, true);
        d.ranges = buffer(2 * sizeof(DrawRange), true);
        run(cmd, @"batch_winners", @[ tris, keys, d.vertices, d.indices, hash, d.ranges, pair(num, hashSize), view ], 2);
        checked(cmd);
        for (int i = 0; i < 2; ++i)
            if (((DrawRange *)d.ranges.contents)[i].failed)
                throw std::runtime_error("Cannot rebase this camera without changing shader inputs");
        d.batchMs = seconds(start) * 1000;
        start = Clock::now();
        raster.upload(d.vertices, d.indices);
        d.uploadMs = seconds(start) * 1000;
        return d;
    }
};
