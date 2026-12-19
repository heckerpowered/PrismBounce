#include "metal_host.h"
#include <array>
int main(int argc, char **argv) {
    @autoreleasepool {
        try {
            if (argc != 8 && argc != 10)
                throw std::runtime_error("usage: grove-probe graph kernels-folder seed step index probes result [models-folder geometry-result]");
            auto gpu = MTLCreateSystemDefaultDevice();
            if (!gpu)
                throw std::runtime_error("Metal unavailable");
            NSError *e = nil;
            auto file = [&](NSString *path) {auto s=[NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&e];if(!s)throw std::runtime_error(e.localizedDescription.UTF8String);return s; };
            auto shader = [@[ file(@(argv[1])), file([@(argv[2]) stringByAppendingPathComponent:@"grove_placement.metal"]), file([@(argv[2]) stringByAppendingPathComponent:@"grove_probe.metal"]), file([@(argv[2]) stringByAppendingPathComponent:@"block_model_faces.metal"]), file([@(argv[2]) stringByAppendingPathComponent:@"geometry_probe.metal"]) ] componentsJoinedByString:@"\n"];
            auto opts = [MTLCompileOptions new];
            opts.mathMode = MTLMathModeSafe;
            opts.mathFloatingPointFunctions = MTLMathFloatingPointFunctionsPrecise;
            auto lib = [gpu newLibraryWithSource:shader options:opts error:&e];
            if (!lib)
                throw std::runtime_error(e.localizedDescription.UTF8String);
            auto pipe = [gpu newComputePipelineStateWithFunction:[lib newFunctionWithName:@"grove_probe"] error:&e];
            if (!pipe)
                throw std::runtime_error(e.localizedDescription.UTF8String);
            auto probes = load(gpu, @(argv[6]));
            if (probes.length % 12)
                throw std::runtime_error("Malformed probes");
            size_t n = probes.length / 12;
            uint64_t world = std::stoull(argv[3]);
            std::array<uint32_t, 2> feature = {uint32_t(std::stoul(argv[4])), uint32_t(std::stoul(argv[5]))};
            auto key = [gpu newBufferWithBytes:&world length:8 options:MTLResourceStorageModeShared], cfg = [gpu newBufferWithBytes:feature.data() length:8 options:MTLResourceStorageModeShared];
            auto rec = [gpu newBufferWithLength:20 * n options:MTLResourceStorageModeShared], occ = [gpu newBufferWithLength:1296 * n options:MTLResourceStorageModeShared];
            auto cmd = [[gpu newCommandQueue] commandBuffer];
            dispatch(cmd, pipe, @[ key, cfg, probes, rec, occ ], n);
            checked(cmd);
            std::ofstream f(argv[7], std::ios::binary);
            f.write((const char *)rec.contents, rec.length);
            f.write((const char *)occ.contents, occ.length);
            f.close();
            if (!f)
                throw std::runtime_error("Incomplete result");
            if (argc == 10) {
                auto directory = @(argv[8]);
                auto quads = load(gpu, [directory stringByAppendingPathComponent:@"models.bin"]), sides = load(gpu, [directory stringByAppendingPathComponent:@"sides.bin"]), ranges = load(gpu, [directory stringByAppendingPathComponent:@"ranges.bin"]);
                if (quads.length % 100 || sides.length != 11 * 11 * 6 || ranges.length != 12 * 4 || n < 24)
                    throw std::runtime_error("Invalid model fixtures");
                auto pipeline = [&](NSString *name) {auto p=[gpu newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:&e];if(!p)throw std::runtime_error(e.localizedDescription.UTF8String);return p; };
                auto snow = pipeline(@"fixture_snow"), mesh = pipeline(@"grove_model_probe"), prefix = pipeline(@"face_offsets");
                auto memory = [&](NSUInteger len) { return [gpu newBufferWithLength:len options:MTLResourceStorageModeShared]; };
                auto arg = [&](auto v) { return [gpu newBufferWithBytes:&v length:sizeof(v) options:MTLResourceStorageModeShared]; };
                constexpr uint32_t cells = 24 * 1296;
                auto counts = memory(cells * 4), offsets = memory((1 + cells) * 4), scratch = memory(100);
                auto queue = [gpu newCommandQueue];
                auto plan = [queue commandBuffer];
                dispatch(plan, snow, @[ occ ], 24 * 81);
                dispatch(plan, mesh, @[ occ, quads, ranges, sides, counts, offsets, scratch, arg(std::array<uint32_t, 2>{0, 11}) ], cells);
                dispatch(plan, prefix, @[ counts, offsets, arg(cells) ], 1);
                checked(plan);
                auto length = ((const uint32_t *)offsets.contents)[cells];
                if (!length)
                    throw std::runtime_error("Empty model comparison");
                auto faces = memory(size_t(length) * 100);
                auto build = [queue commandBuffer];
                dispatch(build, mesh, @[ occ, quads, ranges, sides, counts, offsets, faces, arg(std::array<uint32_t, 2>{1, 11}) ], cells);
                checked(build);
                std::ofstream out(argv[9], std::ios::binary);
                out.write((const char *)faces.contents, faces.length);
                out.close();
                if (!out)
                    throw std::runtime_error("Incomplete model output");
            }
            std::cout << gpu.name.UTF8String << " grove probes=" << n << "\n";
            return 0;
        } catch (const std::exception &e) {
            std::cerr << e.what() << "\n";
            return 1;
        }
    }
}
