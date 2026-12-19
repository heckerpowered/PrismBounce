#include "metal_host.h"
#include "draw_finish.h"
int main(int argc, char **argv) {
    @autoreleasepool {
        try {
            const bool drawable = argc == 6 && std::string(argv[5]) == "--drawable";
            if (argc != 5 && !drawable)
                throw std::runtime_error("usage: grid-metal compiled-router world-seed camera-directory output [--drawable]");
            auto gpu = MTLCreateSystemDefaultDevice();
            if (!gpu)
                throw std::runtime_error("Metal unavailable");
            NSString *dir = @(argv[1]), *view = @(argv[3]);
            NSError *error = nil;
            auto opts = [MTLCompileOptions new];
            opts.mathMode = MTLMathModeSafe;
            opts.mathFloatingPointFunctions = MTLMathFloatingPointFunctionsPrecise;
            auto t = Clock::now();
            auto source = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"surface.metal"] encoding:NSUTF8StringEncoding error:&error];
            if (!source)
                throw std::runtime_error(error.localizedDescription.UTF8String);
            if (drawable) {
                auto path = std::filesystem::absolute(argv[0]).parent_path() / "finish.metal";
                NSString *extra = [NSString stringWithContentsOfFile:@(path.c_str()) encoding:NSUTF8StringEncoding error:&error];
                if (!extra)
                    throw std::runtime_error(error.localizedDescription.UTF8String);
                source = [source stringByAppendingString:extra];
            }
            auto lib = [gpu newLibraryWithSource:source options:opts error:&error];
            if (!lib)
                throw std::runtime_error(error.localizedDescription.UTF8String);
            auto pipe = [&](NSString *name) {auto fn=[lib newFunctionWithName:name];auto p=[gpu newComputePipelineStateWithFunction:fn error:&error];if(!p)throw std::runtime_error(error.localizedDescription.UTF8String);return p; };
            auto seed = pipe(@"seed_octaves"), raysPipe = pipe(@"collect_rays"), possiblePipe = pipe(@"possible_cells"), gather = pipe(@"gather_columns");
            auto cols = pipe(@"column_graph"), corners = pipe(@"corner_graph"), surface = pipe(@"find_surface"), gridPipe = pipe(@"fluid_grid"), fluid = pipe(@"fluid_cells"), wetPipe = pipe(@"wet_surface"), matPipe = pipe(@"surface_material");
            auto scatter = pipe(@"scatter_surface"), emit = pipe(@"emit_quads");
            auto floorsPipe=pipe(@"candidate_floors"), cutsPipe=pipe(@"coarse_cutoffs"), solidBound=pipe(@"solid_ceiling"), fluidBound=pipe(@"fluid_ceiling");
            auto combine=pipe(@"combine_ceilings"), narrow=pipe(@"narrow_cells");
            double setup = seconds(t);
            auto data = [&](NSString *root, NSString *file) { return load(gpu, [root stringByAppendingPathComponent:file]); };
            auto recipes = data(dir, @"recipes.bin"), smear = data(dir, @"smears.bin"), layers = data(dir, @"layers.bin"), tree = data(dir, @"tree.bin"), palette = data(dir, @"materials.bin");
            auto radii = data(view, @"radii.bin"), az = data(view, @"angles.bin"), cam = data(view, @"camera.bin"), depth = data(view, @"depth.bin"), atlas = data(view, @"atlas.bin");
            NSUInteger nr = radii.length / 8 - 1, nc = nr * 1536, nv = (nr + 1) * 1537;
            if (nr < 32 || nr % 32 || nr > 1664 || az.length != 1537 * 16 || depth.length != 17 * 43 * 960 * 4 || cam.length != 96 || atlas.length != 8 * 16)
                throw std::runtime_error("Invalid fixed-view geometry");
            auto buffer = [&](NSUInteger len, MTLResourceOptions mode) {auto b=[gpu newBufferWithLength:len options:mode];if(!b)throw std::runtime_error("GPU allocation");return b; };
            auto tmp = [&](NSUInteger size) { return buffer(size, MTLResourceStorageModePrivate); };
            auto val = [&](uint32_t v) { return [gpu newBufferWithBytes:&v length:4 options:MTLResourceStorageModeShared]; };
            uint64_t world = std::stoull(argv[2]);
            auto key = [gpu newBufferWithBytes:&world length:8 options:MTLResourceStorageModeShared];
            auto table = tmp(smear.length / 8 * 288), counts = tmp(1536 * 4), rays = tmp(1536 * 128 * 12), possible = tmp(nc);
            auto queryCount = val(0), ids = tmp(nv * 4), xz = tmp(nv * 8), rows = val(nr), attrs = tmp(nv * 16);
            auto queue = [gpu newCommandQueue];
            std::unique_ptr<DrawFinish> finish;
            if (drawable)
                finish = std::make_unique<DrawFinish>(gpu, queue, lib, view, depth);
            t = Clock::now();
            auto cmd = [queue commandBuffer];
            auto zero = [cmd blitCommandEncoder];
            [zero fillBuffer:counts range:NSMakeRange(0, counts.length) value:0];
            [zero endEncoding];
            dispatch(cmd, seed, @[ key, recipes, smear, table ], recipes.length / 48);
            dispatch(cmd, raysPipe, @[ depth, cam, counts, rays ], 17 * 960 * 43);
            dispatch(cmd, possiblePipe, @[ radii, counts, rays, cam, possible ], nc);
            dispatch(cmd, gather, @[ possible, radii, az, cam, queryCount, ids, xz, rows ], nv);
            checked(cmd);
            NSUInteger queries = *(uint32_t *)queryCount.contents;
            double plan = cmd.GPUEndTime - cmd.GPUStartTime, total = 0;
            const NSUInteger originalQueries=queries;
            auto broadStart=Clock::now();
            auto floors=tmp(nc*4),topBounds=tmp(nv*2);
            auto cuts=tmp(std::max<NSUInteger>(1,queries)*2),bodyUpper=tmp(std::max<NSUInteger>(1,queries)*8),waterUpper=tmp(std::max<NSUInteger>(1,queries)*18);
            auto bounds=[queue commandBuffer];
            dispatch(bounds,floorsPipe,@[radii,counts,rays,cam,floors],nc);
            if(queries){
                dispatch(bounds,cutsPipe,@[ids,floors,rows,cuts],queries);
                dispatch(bounds,solidBound,@[xz,table,layers,cuts,bodyUpper],queries*4);
                dispatch(bounds,fluidBound,@[xz,table,layers,cuts,waterUpper],queries*9);
                dispatch(bounds,combine,@[ids,bodyUpper,waterUpper,topBounds],queries);
            }
            dispatch(bounds,narrow,@[radii,floors,topBounds,possible],nc);
            auto reset=[bounds blitCommandEncoder];
            [reset fillBuffer:queryCount range:NSMakeRange(0,4) value:0];[reset endEncoding];
            dispatch(bounds,gather,@[possible,radii,az,cam,queryCount,ids,xz,rows],nv);
            checked(bounds);queries=*(uint32_t*)queryCount.contents;
            double broadSeconds=seconds(broadStart);
            NSUInteger cap = 2048;
            auto batch = tmp(cap * 8), col = tmp(cap * 4 * 16), knots = tmp(cap * 4 * 49 * 5 * 4), solid = tmp(cap * 4), grid = tmp(cap * 345 * 2), cells = tmp(cap * 144 * 16), wet = tmp(cap * 8), material = tmp(cap * 24);
            for (NSUInteger i = 0; i < queries; i += cap) {
                @autoreleasepool {
                    auto pass = [queue commandBuffer];
                    NSUInteger n = MIN(cap, queries - i);
                    auto copy = [pass blitCommandEncoder];
                    [copy copyFromBuffer:xz sourceOffset:i * 8 toBuffer:batch destinationOffset:0 size:n * 8];
                    [copy endEncoding];
                    dispatch(pass, cols, @[ batch, table, layers, col ], n * 4);
                    dispatch(pass, corners, @[ batch, table, layers, col, knots ], n * 4, 49);
                    dispatch(pass, surface, @[ batch, knots, solid ], n);
                    dispatch(pass, gridPipe, @[ batch, table, layers, grid ], n, 345);
                    dispatch(pass, fluid, @[ batch, table, layers, grid, cells, key ], n, 144);
                    dispatch(pass, wetPipe, @[ batch, table, layers, knots, grid, cells, solid, wet ], n);
                    dispatch(pass, matPipe, @[ batch, table, layers, wet, tree, palette, material ], n);
                    dispatch(pass, scatter, @[ material, ids, val(i), attrs ], n);
                    checked(pass);
                    total += pass.GPUEndTime - pass.GPUStartTime;
                }
            }
            auto emitted = val(0);
            double meshTime = 0;
            auto mesh = [&](id<MTLBuffer> dest, bool countOnly) {
        *(uint32_t*)emitted.contents=0;auto pass=[queue commandBuffer];
        dispatch(pass,emit,@[possible,radii,az,cam,counts,rays,attrs,atlas,emitted,dest,val(countOnly)],nc);checked(pass);
        meshTime+=pass.GPUEndTime-pass.GPUStartTime;return *(uint32_t*)emitted.contents; };
            uint32_t count = mesh(tmp(124), true);
            auto quads = buffer(MAX(124ul, NSUInteger(count) * 124), MTLResourceStorageModeShared);
            if (mesh(quads, false) != count)
                throw std::runtime_error("Inconsistent quad count");
            double elapsed = seconds(t);
            if (drawable) {
                Drawable d = finish->process(quads, count);
                double ready = seconds(t);
                d.save(argv[4]);
                auto draws = (DrawRange *)d.ranges.contents;
                std::cout << "{\"gpu\":\"" << gpu.name.UTF8String << "\",\"columns\":" << queries << ",\"broad_columns\":" << originalQueries << ",\"bound_s\":" << broadSeconds << ",\"exact_gpu_s\":" << total << ",\"candidate_triangles\":" << d.beforeClip << ",\"seam_candidates\":" << d.seamTriangles << ",\"clipped_triangles\":" << d.afterClip << ",\"field_winners\":" << d.fieldWinners << ",\"native_triangles\":" << d.nativeCount << ",\"layer_indices\":[" << draws[0].count << "," << draws[1].count << "],\"layer_vertices\":[" << draws[0].vertexCount << "," << draws[1].vertexCount << "],\"seed_to_quads_s\":" << elapsed << ",\"clip_ms\":" << d.clipMs << ",\"visibility_ms\":" << d.visibilityMs << ",\"batch_ms\":" << d.batchMs << ",\"gl_upload_ms\":" << d.uploadMs << ",\"seed_to_drawable_s\":" << ready << "}\n";
                return 0;
            }
            std::ofstream f(argv[4], std::ios::binary);
            f.write((char *)quads.contents, count * 124);
            f.close();
            if (!f)
                throw std::runtime_error("Incomplete mesh");
            std::cout << "{\"gpu\":\"" << gpu.name.UTF8String << "\",\"seed\":" << world << ",\"columns\":" << queries << ",\"triangles_before_raster\":" << count * 2 << ",\"pipeline_setup_s\":" << setup << ",\"seed_and_plan_gpu_s\":" << plan << ",\"attributes_gpu_s\":" << total << ",\"mesh_gpu_s\":" << meshTime << ",\"generation_wall_s\":" << elapsed << "}\n";
            return 0;
        } catch (const std::exception &e) {
            std::cerr << e.what() << "\n";
            return 1;
        }
    }
}
