#include "metal_host.h"
#include <array>
int main(int argc, char **argv) {
    @autoreleasepool {
        try {
            if (argc != 5 && argc != 6)
                throw std::runtime_error("usage: grove-world surface.metal sources-dir domain-dir seed [model-dir]");
            auto gpu = MTLCreateSystemDefaultDevice();
            if (!gpu)
                throw std::runtime_error("Metal unavailable");
            NSError *error = nil;
            NSString *src = @(argv[2]), *root = @(argv[3]);
            auto read = [&](NSString *p) {auto text=[NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:&error];if(!text)throw std::runtime_error(error.localizedDescription.UTF8String);return text; };
            auto code = [NSMutableArray arrayWithObject:read(@(argv[1]))];
            for (NSString *file in @[ @"grove_placement.metal", @"block_model_faces.metal", @"geometry_probe.metal", @"grove_world.metal" ])
                [code addObject:read([src stringByAppendingPathComponent:file])];
            auto opts = [MTLCompileOptions new];
            opts.mathMode = MTLMathModeSafe;
            opts.mathFloatingPointFunctions = MTLMathFloatingPointFunctionsPrecise;
            auto lib = [gpu newLibraryWithSource:[code componentsJoinedByString:@"\n"] options:opts error:&error];
            if (!lib)
                throw std::runtime_error(error.localizedDescription.UTF8String);
            auto pipe = [&](NSString *k) {auto p=[gpu newComputePipelineStateWithFunction:[lib newFunctionWithName:k] error:&error];if(!p)throw std::runtime_error(error.localizedDescription.UTF8String);return p; };
            auto data = [&](NSString *p, NSString *f) { return load(gpu, [p stringByAppendingPathComponent:f]); };
            auto mem = [&](size_t n) {auto b=[gpu newBufferWithLength:n options:MTLResourceStorageModeShared];if(!b)throw std::runtime_error("Insufficient GPU memory");return b; };
            auto val = [&](auto x) { return [gpu newBufferWithBytes:&x length:sizeof(x) options:MTLResourceStorageModeShared]; };
            auto write = [&](NSString *name, id<MTLBuffer> b) {std::ofstream out([root stringByAppendingPathComponent:name].fileSystemRepresentation,std::ios::binary);out.write((const char*)b.contents,b.length);out.close();if(!out)throw std::runtime_error("Incomplete grove output"); };
            auto domain = data(root, @"domain.bin"), tiles = data(root, @"lookup.bin"), chunks = data(root, @"chunks.bin"), far = data(root, @"far.bin"), ground = data(root, @"ground.bin");
            size_t n = chunks.length / 8, columns = n * 256;
            auto size = (int *)domain.contents;
            if (!n || chunks.length != 8 * n || domain.length != 16 || size[2] <= 0 || size[3] <= 0 || tiles.length != size_t(size[2]) * size[3] * 4 || far.length != n || ground.length != 24 * columns)
                throw std::runtime_error("Invalid domain");
            NSString *modelDir = argc == 6 ? @(argv[5]) : src;
            auto model = data(modelDir, @"models.bin"), sides = data(modelDir, @"sides.bin"), ranges = data(modelDir, @"ranges.bin");
            auto key = val(uint64_t(std::stoull(argv[4]))), forest = mem(columns * 24), stats = mem(n * 16), counts = mem(columns * 4), offsets = mem((1 + columns) * 4);
            auto trees = pipe(@"write_grove_row"), mesh = pipe(@"mesh_grove"), scan = pipe(@"face_offsets");
            auto queue = [gpu newCommandQueue];
            auto c = [queue commandBuffer];
            auto clear = [c blitCommandEncoder];
            [clear fillBuffer:forest range:NSMakeRange(0, forest.length) value:0];
            [clear endEncoding];
            for (int row = 0; row < size[3]; row++)
                dispatch(c, trees, @[ key, domain, tiles, ground, forest, val(row), stats ], 1);
            auto scratch = mem(128);
            dispatch(c, mesh, @[ ground, forest, domain, tiles, chunks, far, model, sides, ranges, scratch, counts, offsets, val(std::array<uint32_t, 2>{0, 0}) ], columns);
            dispatch(c, scan, @[ counts, offsets, val(uint32_t(columns)) ], 1);
            checked(c);
            uint32_t faces = ((uint32_t *)offsets.contents)[columns];
            if (!faces)
                throw std::runtime_error("Empty grove mesh");
            auto result = mem(size_t(faces) * 128);
            auto draw = [queue commandBuffer];
            dispatch(draw, mesh, @[ ground, forest, domain, tiles, chunks, far, model, sides, ranges, result, counts, offsets, val(std::array<uint32_t, 2>{1, 0}) ], columns);
            checked(draw);
            write(@"forest.bin", forest);
            write(@"quads.bin", result);
            write(@"counts.bin", stats);
            std::cout << gpu.name.UTF8String << " cols " << columns << " visible-facing quads " << faces << "\n";
            return 0;
        } catch (const std::exception &e) {
            std::cerr << e.what() << "\n";
            return 1;
        }
    }
}
