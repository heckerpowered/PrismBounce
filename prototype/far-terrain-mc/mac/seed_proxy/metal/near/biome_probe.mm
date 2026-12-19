#include "metal_host.h"
int main(int argc, char **argv) {
    @autoreleasepool {
        try {
            if (argc != 6)
                throw std::runtime_error("usage: biome-probe graph-dir zoom.metal seed xyz0.bin output.bin");
            auto gpu = MTLCreateSystemDefaultDevice();
            if (!gpu)
                throw std::runtime_error("Metal unavailable");
            NSError *e = nil;
            NSString *dir = @(argv[1]);
            auto read = [&](NSString *path) {auto source=[NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&e];if(!source)throw std::runtime_error(e.localizedDescription.UTF8String);return source; };
            auto opts = [MTLCompileOptions new];
            opts.mathMode = MTLMathModeSafe;
            opts.mathFloatingPointFunctions = MTLMathFloatingPointFunctionsPrecise;
            auto source = [@[ read([dir stringByAppendingPathComponent:@"surface.metal"]), read(@(argv[2])) ] componentsJoinedByString:@"\n"];
            auto lib = [gpu newLibraryWithSource:source options:opts error:&e];
            if (!lib)
                throw std::runtime_error(e.localizedDescription.UTF8String);
            auto pipe = [&](NSString *name) {auto p=[gpu newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:&e];if(!p)throw std::runtime_error(e.localizedDescription.UTF8String);return p; };
            auto data = [&](NSString *name) { return load(gpu, [dir stringByAppendingPathComponent:name]); };
            auto input = load(gpu, @(argv[4]));
            if (input.length % 16)
                throw std::runtime_error("Invalid coordinates");
            size_t n = input.length / 16;
            auto rec = data(@"recipes.bin"), smear = data(@"smears.bin"), layers = data(@"layers.bin"), tree = data(@"tree.bin");
            auto oct = [gpu newBufferWithLength:smear.length / 8 * 288 options:MTLResourceStorageModePrivate];
            uint64_t s = std::stoull(argv[3]);
            auto world = [gpu newBufferWithBytes:&s length:8 options:MTLResourceStorageModeShared];
            auto key = [gpu newBufferWithLength:8 options:MTLResourceStorageModeShared], out = [gpu newBufferWithLength:n * 24 options:MTLResourceStorageModeShared];
            auto cmd = [[gpu newCommandQueue] commandBuffer];
            dispatch(cmd, pipe(@"seed_octaves"), @[ world, rec, smear, oct ], rec.length / 48);
            dispatch(cmd, pipe(@"world_zoom_seed"), @[ world, key ], 1);
            dispatch(cmd, pipe(@"near_biomes"), @[ input, key, oct, layers, tree, out ], n);
            checked(cmd);
            std::ofstream file(argv[5], std::ios::binary);
            file.write((const char *)out.contents, out.length);
            file.close();
            if (!file)
                throw std::runtime_error("Incomplete output");
            std::cout << gpu.name.UTF8String << " zoom seed " << *(uint64_t *)key.contents << " positions " << n << "\n";
            return 0;
        } catch (const std::exception &e) {
            std::cerr << e.what() << "\n";
            return 1;
        }
    }
}
