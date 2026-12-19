#include "metal_host.h"
int main(int argc, char **argv) {
    @autoreleasepool {
        try {
            if (argc != 5 && argc != 6)
                throw std::runtime_error("usage: sparse-metal generated-directory world-seed input-i32xz output-i32 [near-kernels-folder]");
            auto gpu = MTLCreateSystemDefaultDevice();
            if (!gpu)
                throw std::runtime_error("No Metal GPU");
            NSString *dir = @(argv[1]);
            NSError *error = nil;
            auto opts = [MTLCompileOptions new];
            opts.mathMode = MTLMathModeSafe;
            opts.mathFloatingPointFunctions = MTLMathFloatingPointFunctionsPrecise;
            NSString *shader = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"surface.metal"] encoding:NSUTF8StringEncoding error:&error];
            if (!shader)
                throw std::runtime_error(error.localizedDescription.UTF8String);
            const bool groveSoil = argc == 6;
            if (groveSoil) {
                auto sources = [NSMutableArray arrayWithObject:shader];
                for (NSString *name in @[@"biome_zoom.metal", @"grove_soil.metal"]) {
                    NSString *extra = [NSString stringWithContentsOfFile:[@(argv[5]) stringByAppendingPathComponent:name] encoding:NSUTF8StringEncoding error:&error];
                    if (!extra) throw std::runtime_error(error.localizedDescription.UTF8String);
                    [sources addObject:extra];
                }
                shader = [sources componentsJoinedByString:@"\n"];
            }
            auto before = Clock::now();
            auto lib = [gpu newLibraryWithSource:shader options:opts error:&error];
            if (!lib)
                throw std::runtime_error(error.localizedDescription.UTF8String);
            auto pipeline = [&](NSString *name) {auto fn=[lib newFunctionWithName:name];
        if(!fn)throw std::runtime_error(name.UTF8String);
        auto p=[gpu newComputePipelineStateWithFunction:fn error:&error];
        if(!p)throw std::runtime_error(error.localizedDescription.UTF8String);return p; };
            auto seed = pipeline(@"seed_octaves"), cols = pipeline(@"column_graph"), corners = pipeline(@"corner_graph"), surface = pipeline(@"find_surface");
            auto gridPipe = pipeline(@"fluid_grid"), cellPipe = pipeline(@"fluid_cells"), wetPipe = pipeline(@"wet_surface");
            auto materialPipe = pipeline(groveSoil ? @"near_surface_material" : @"surface_material");
            double compile = seconds(before);
            auto recipe = load(gpu, [dir stringByAppendingPathComponent:@"recipes.bin"]), smear = load(gpu, [dir stringByAppendingPathComponent:@"smears.bin"]), layers = load(gpu, [dir stringByAppendingPathComponent:@"layers.bin"]);
            auto tree = load(gpu, [dir stringByAppendingPathComponent:@"tree.bin"]), palette = load(gpu, [dir stringByAppendingPathComponent:@"materials.bin"]);
            uint64_t world = std::stoull(argv[2]);
            auto key = [gpu newBufferWithBytes:&world length:8 options:MTLResourceStorageModeShared];
            auto scratch = [&](NSUInteger n) {auto b=[gpu newBufferWithLength:n options:MTLResourceStorageModePrivate];if(!b)throw std::runtime_error("GPU allocation");return b; };
            auto tables = scratch(smear.length / 8 * 288);
            auto queue = [gpu newCommandQueue];
            auto cmd = [queue commandBuffer];
            id<MTLBuffer> zoomKey = groveSoil ? scratch(8) : nil;
            if (groveSoil) dispatch(cmd, pipeline(@"world_zoom_seed"), @[key, zoomKey], 1);
            dispatch(cmd, seed, @[ key, recipe, smear, tables ], recipe.length / 48);
            checked(cmd);
            double seedTime = cmd.GPUEndTime - cmd.GPUStartTime;
            auto input = load(gpu, @(argv[3]));
            if (input.length % 8)
                throw std::runtime_error("Invalid coordinate buffer");
            NSUInteger total = input.length / 8, cap = MIN(total, 512ul);
            auto batch = [gpu newBufferWithLength:cap * 8 options:MTLResourceStorageModeShared];
            auto col = scratch(cap * 4 * 16), knots = scratch(cap * 4 * 49 * 5 * 4);
            auto grid = scratch(cap * 345 * 2), cells = scratch(cap * 144 * 16), solid = scratch(cap * 4);
            auto wet = scratch(cap * 8);
            auto out = [gpu newBufferWithLength:cap * 24 options:MTLResourceStorageModeShared];
            std::ofstream f(argv[4], std::ios::binary);
            double eval = 0;
            before = Clock::now();
            for (NSUInteger first = 0; first < total; first += cap) {
                @autoreleasepool {
                    NSUInteger n = MIN(cap, total - first);
                    memcpy(batch.contents, (char *)input.contents + first * 8, n * 8);
                    auto pass = [queue commandBuffer];
                    dispatch(pass, cols, @[ batch, tables, layers, col ], n * 4);
                    dispatch(pass, corners, @[ batch, tables, layers, col, knots ], n * 4, 49);
                    dispatch(pass, surface, @[ batch, knots, solid ], n);
                    dispatch(pass, gridPipe, @[ batch, tables, layers, grid ], n, 345);
                    dispatch(pass, cellPipe, @[ batch, tables, layers, grid, cells, key ], n, 144);
                    dispatch(pass, wetPipe, @[ batch, tables, layers, knots, grid, cells, solid, wet ], n);
                    NSArray *materialInputs = @[batch, tables, layers, wet, tree, palette, out];
                    if (groveSoil) materialInputs = [materialInputs arrayByAddingObject:zoomKey];
                    dispatch(pass, materialPipe, materialInputs, n);
                    checked(pass);
                    eval += pass.GPUEndTime - pass.GPUStartTime;
                    f.write((char *)out.contents, n * 24);
                }
            }
            if (!f)
                throw std::runtime_error("Incomplete output");
            std::cout << "{\"gpu\":\"" << gpu.name.UTF8String << "\",\"columns\":" << total << ",\"compile_s\":" << compile << ",\"seed_gpu_s\":" << seedTime << ",\"terrain_gpu_s\":" << eval << ",\"batch_wall_s\":" << seconds(before) << "}\n";
            return 0;
        } catch (const std::exception &ex) {
            std::cerr << ex.what() << "\n";
            return 1;
        }
    }
}
