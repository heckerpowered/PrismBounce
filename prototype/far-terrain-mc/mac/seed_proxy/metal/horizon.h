#pragma once
#include "full_raster.h"
#include <iomanip>
#include <sstream>
#include <string>
#include <cmath>
#include <bit>

namespace horizon {
static void indirect(id<MTLCommandBuffer> cmd,id<MTLComputePipelineState> pipe,NSArray<id<MTLBuffer>> *buffers,id<MTLBuffer> args,NSUInteger wordOffset) {
    auto enc=[cmd computeCommandEncoder];
    [enc setComputePipelineState:pipe];
    for(NSUInteger i=0;i<buffers.count;i++) [enc setBuffer:buffers[i] offset:0 atIndex:i];
    [enc dispatchThreadgroupsWithIndirectBuffer:args indirectBufferOffset:wordOffset*4 threadsPerThreadgroup:MTLSizeMake(32,1,1)];
    [enc endEncoding];
}

struct Band {
    uint32_t first, rows, columns, tiles;
    float nearRadius, farRadius, startRadius, joinRadius;
    uint32_t rowsPerFloor;
};
struct Chunk {
    id<MTLBuffer> ranges, vertices;
};
using Buffer = id<MTLBuffer>;
// This program and plan come from the same exported graph as the
// near solver. The standalone polar generator has no lattice program.
struct AxisProgram {
    NSString *source;
    Buffer plan;
    size_t layers, elementBytes;
};
struct Output {
    std::vector<Chunk> chunks;
    std::string metrics;

    void save(const char *path) const {
        std::ofstream out(path, std::ios::binary);
        auto u32 = [&](uint32_t n) { out.write(reinterpret_cast<const char *>(&n), 4); };
        out.write("PBC1", 4);
        u32(uint32_t(chunks.size()));
        for (const auto &chunk : chunks) {
            u32(uint32_t(chunk.ranges.length));
            u32(uint32_t(chunk.vertices.length));
            out.write((const char *)chunk.ranges.contents, chunk.ranges.length);
            out.write((const char *)chunk.vertices.contents, chunk.vertices.length);
        }
        out.close();
        if (!out)
            throw std::runtime_error("Incomplete drawable file");
    }
};

// Pipeline creation is independent of the view's depth. No OpenGL
// objects or mutable terrain buffers may cross the compiler thread.
class Pipelines {
    using Kernel=id<MTLComputePipelineState>;
    id<MTLDevice> gpu;
    NSString *graph;
    bool nearBand,sparse;
    AxisProgram program;
    double compileTime;
    Kernel weights,aquifers,seed,zoomSeed,floorPipe,sites,body,water,upper,cellsPipe;
    Kernel cols,corners,surface,gridPipe,fluid,wetPipe,mat,scatter;
    Kernel sourcesPipe,reuseColumns,waterTasks,extraSize,highSize,pressure;
    Kernel intern,request,workSize,buildAxes,firstKnots,probe,prepare,restore;
    Kernel gridIntern,gridScatter,sampleGrid,sampleCells,sea;
    Kernel origins,geometry,mark,tileCounts,scan,compact,members,pack,visible;

public:
    Pipelines(id<MTLDevice> device,NSString *graphPath,NSString *src,NSString *nearSource,bool compactGrid,const AxisProgram &axes);
    Output generate(NSString *view,uint64_t world,Buffer currentDepth,double waitSeconds) const;
    double compileSeconds() const { return compileTime; }
};

inline Pipelines::Pipelines(id<MTLDevice> device,NSString *graphPath,NSString *src,NSString *nearSource,bool compactGrid,const AxisProgram &axes)
    :gpu(device),graph(graphPath),nearBand(nearSource!=nil),sparse(compactGrid),program(axes) {
    auto entered=Clock::now();
    NSError *err = nil;
    auto shader = [&](NSString *folder, NSString *file) {
        auto s = [NSString stringWithContentsOfFile:[folder stringByAppendingPathComponent:file] encoding:NSUTF8StringEncoding error:&err];
        if (!s)
            throw std::runtime_error(err.localizedDescription.UTF8String);
        return s;
    };
    auto sources = [NSMutableArray arrayWithObject:shader(graph, @"surface.metal")];
    if (nearBand) {
        [sources addObject:shader(nearSource, @"biome_zoom.metal")];
        [sources addObject:shader(nearSource, @"near_surface.metal")];
    }
    Buffer plan=sparse?program.plan:nil;
    if(plan) [sources addObject:program.source];
    [sources addObject:shader(src, @"finish.metal")];
    [sources addObject:shader(src, @"full_view.metal")];
    [sources addObject:shader(src, @"horizon.metal")];
    NSString *source = [sources componentsJoinedByString:@"\n"];
    auto opts = [MTLCompileOptions new];
    opts.mathMode = MTLMathModeSafe;
    opts.mathFloatingPointFunctions = MTLMathFloatingPointFunctionsPrecise;
    auto library = [gpu newLibraryWithSource:source options:opts error:&err];
    if (!library)
        throw std::runtime_error(err.localizedDescription.UTF8String);
    auto pipe = [&](NSString *name) {
        auto f = [library newFunctionWithName:name];
        auto p = [gpu newComputePipelineStateWithFunction:f error:&err];
        if (!p)
            throw std::runtime_error(err.localizedDescription.UTF8String);
        return p;
    };
    weights=pipe(@"horizon_weights");
    aquifers=pipe(@"horizon_aquifers");
    zoomSeed=nearBand?pipe(@"world_zoom_seed"):nil;
    seed = pipe(@"seed_octaves");
    floorPipe= pipe(sparse ? @"horizon_floors" : @"band_floors");
    sites= pipe(@"band_sites");
    body= pipe(sparse?@"horizon_ceiling":@"solid_ceiling");
    water= pipe(sparse?@"horizon_water":@"fluid_ceiling");
    upper= pipe(@"horizon_bounds");
    cellsPipe= pipe(@"band_cells");
    cols = pipe(@"column_graph");
    corners= pipe(@"corner_graph");
    surface= pipe(@"find_surface");
    gridPipe= pipe(@"fluid_grid");
    fluid= pipe(@"fluid_cells");
    wetPipe= pipe(@"wet_surface");
    mat= pipe(nearBand ? @"near_surface_material" : @"surface_material");
    scatter= pipe(@"scatter_surface");
    waterTasks=sparse?pipe(@"horizon_water_tasks"):nil;
    sourcesPipe=sparse?pipe(@"horizon_sources"):nil;
    reuseColumns=sparse?pipe(@"horizon_columns"):nil;
    extraSize=pipe(@"horizon_extra_size");
    highSize=pipe(@"pressure_size");
    pressure=pipe(@"horizon_pressure");
    intern=pipe(@"horizon_intern");
    request=pipe(@"horizon_request");
    workSize=pipe(@"horizon_work_size");
    buildAxes=plan?pipe(@"horizon_axes"):nil;
    firstKnots=pipe(plan?@"horizon_lattice_knots":@"horizon_knots");
    probe=pipe(@"horizon_probe");
    prepare=pipe(@"horizon_queue");
    restore=pipe(@"horizon_restore");
    gridIntern=pipe(@"horizon_grid_intern");
    gridScatter=pipe(@"horizon_grid_scatter");
    sampleGrid=pipe(@"horizon_grid");
    sampleCells=pipe(@"horizon_cells");
    sea=pipe(@"horizon_sea");
    origins = pipe(@"tile_origins");
    geometry= pipe(@"band_geometry");
    mark= pipe(@"mark_samples");
    tileCounts= pipe(@"tile_counts");
    scan= pipe(@"exclusive_offsets");
    compact= pipe(@"tile_vertices");
    members=pipe(@"horizon_members");
    pack=pipe(@"horizon_positions");
    visible=pipe(@"horizon_mark");
    if(sparse && (members.threadExecutionWidth!=32 || pressure.threadExecutionWidth!=32)) throw std::runtime_error("Horizon tiles require 32-lane groups");
    compileTime=seconds(entered);
}

// Depth comes from the same invocation and is updated by successive
// bands. Only the outstanding pipeline wait is on the critical path.
inline Output Pipelines::generate(NSString *view,uint64_t world,Buffer currentDepth,double waitSeconds) const {
    auto entered=Clock::now();
    Buffer plan=sparse?program.plan:nil;
    auto input = [&](NSString *dir, NSString *name) { return load(gpu, [dir stringByAppendingPathComponent:name]); };
    auto recipes = input(graph, @"recipes.bin"), smears = input(graph, @"smears.bin"), layers = input(graph, @"layers.bin"),
         tree = input(graph, @"tree.bin"), palette = input(graph, @"materials.bin");
    auto radii = input(view, @"radii.bin"), angles = input(view, @"angles.bin"), bearings = input(view, @"bearings.bin"),
         cam = input(view, @"camera.bin"), atlas = input(view, @"atlas.bin"), limits = input(view, @"limits.bin"), eye = input(view, @"eye.bin");
    const unsigned rows = unsigned(radii.length / 8 - 1), columns = unsigned(angles.length / 4 - 1), tiles = (columns + 31) / 32, slab = 128,
                   cap = 8192;
    if (radii.length<17*8 || radii.length%8 || angles.length<8 || angles.length%4 || cam.length!=96 || atlas.length!=128 || limits.length!=8)
        throw std::runtime_error("Invalid horizon view buffers");
    float startRadius=((const float *)radii.contents)[0];
    float endRadius=((const float *)radii.contents)[2*rows];
    float joinRadius=std::min(startRadius+512.f,endRadius);
    if (!std::isfinite(startRadius) || startRadius<0 || !std::isfinite(endRadius) || endRadius<=startRadius || rows % 16 || bearings.length != (columns + 1) * 24ul || eye.length != 32 || endRadius != ((float *)cam.contents)[19] || (nearBand && endRadius!=1536.f))
        throw std::runtime_error("Invalid full-range view");
    auto buffer = [&](size_t n, bool shared = false) {
        auto b = [gpu newBufferWithLength:std::max<size_t>(n, 4) options:shared ? MTLResourceStorageModeShared : MTLResourceStorageModePrivate];
        if (!b)
            throw std::runtime_error("GPU allocation failed");
        return b;
    };
    auto num = [&](uint32_t x) { return [gpu newBufferWithBytes:&x length:4 options:MTLResourceStorageModeShared]; };
    auto depth = currentDepth ? currentDepth : input(view, @"native-depth.bin");
    auto matrices = input(view, @"matrices.bin");
    FullRaster raster(matrices, depth);
    auto queue = [gpu newCommandQueue];
    auto zero = [&](id<MTLCommandBuffer> cmd, Buffer b, uint8_t value = 0) {
        auto blit = [cmd blitCommandEncoder];
        [blit fillBuffer:b range:NSMakeRange(0, b.length) value:value];
        [blit endEncoding];
    };
    auto key = [gpu newBufferWithBytes:&world length:8 options:MTLResourceStorageModeShared];
    const double setup = waitSeconds+seconds(entered);
    auto start = Clock::now();
    auto table = buffer(smears.length / 8 * 288), zeroArg = num(0), oneArg = num(1), counter = num(0);
    size_t nv = (slab + 1) * (columns + 1ul), maxTiles = slab / 16 * tiles, ntri = maxTiles * 1024;
    const uint32_t rowsPerFloor = sparse ? 8 : slab;
    const uint32_t partitions = slab / rowsPerFloor;
    size_t entries=sparse?4*nv:1;
    auto latticeSlots=std::bit_ceil(uint32_t(2*entries));
    auto waterJobs=buffer((sparse?9*nv:1)*4);
    auto latticeMask=num(latticeSlots-1),latticeTable=buffer(latticeSlots*4),latticeOwners=buffer(entries*4);
    auto cornerIndices=buffer(entries*4),bottom=buffer(entries*4),cornerJobs=buffer(entries*4),cornerCount=buffer(16),terms=buffer(entries*16);
    auto intervals = buffer(partitions * 8, true);
    auto slots=std::bit_ceil(uint32_t(2*nv));
    auto tableMask=num(slots-1), hashTable=buffer(slots*4), owners=buffer(nv*4), slack=buffer(8);
    auto floors = buffer(partitions * columns * 4, true), active = buffer(slab * columns), ids = buffer(nv * 4), xz = buffer(nv * 8), cuts = buffer(nv * 2),
         bodyUpper = buffer(nv * 8), fluidUpper = buffer(nv * 18), top = buffer(nv * 2), attrs = buffer(nv * 16);
    auto batch = buffer(cap * 8), col = buffer(cap * 4 * 16), knots = buffer(cap * 4 * 49 * 5 * 4), solid = buffer(cap * 4),
         grid = buffer(cap * 345 * 2), fluidCells = buffer(cap * 144 * 16), wet = buffer(cap * 8), material = buffer(cap * 24);
    auto bounds=buffer(nv*4),fallback=buffer(cap*8),retry=buffer(cap*4),gridJobs=buffer(cap*156*4),extra=buffer(cap*4),args=buffer(43*4,true),resolved=buffer(cap*8);
    auto axes=plan?buffer((4*cap+26)*program.layers*program.elementBytes):nil;
    auto gridOwners=buffer(cap*156*4), uniqueGrid=buffer(cap*156*4);
    // Word offsets match the count followed by the three indirect
    // dispatch dimensions in horizon.metal. The extra probe has two.
    constexpr unsigned gridCount=16, extraCount=20, firstKnotsCount=27, extraKnotsCount=31, uniqueGridCount=35;
    auto firstWord=num(firstKnotsCount), nextWord=num(extraKnotsCount), gridWord=num(gridCount), uniqueWord=num(uniqueGridCount);
    auto knotSlots=std::bit_ceil(uint32_t(8*cap));
    auto knotMask=num(knotSlots-1), knotTable=buffer(knotSlots*4), knotOwners=buffer(cap*4*4), knotFlags=buffer(cap*4*4), knotJobs=buffer(cap*4*10*4);
    size_t retried=0,gridSamples=0,extended=0;
    auto tileData = buffer(maxTiles * 16), vertices = buffer(ntri * 3 * 28), positions = buffer(ntri * 36, true), keep = buffer(ntri * 4),
         hits = buffer(17 * 960 * 540 * 4, true), counts = buffer(maxTiles * 4), offsets = buffer((maxTiles + 1) * 4, true);
    auto local=buffer(ntri), cellIds=buffer(ntri*2), packed=buffer(ntri*36,true), rasterRows=buffer(8,true);
    size_t rasterTriangles=0,readPixels=0;
    std::vector<Chunk> result;
    std::vector<unsigned> slabVertices;
    size_t queried = 0, tested = 0, stored = 0, draws = 0;
    Buffer zoomKey = nearBand ? buffer(8) : nil;
    auto init = [queue commandBuffer];
    if (nearBand) dispatch(init, zoomSeed, @[key, zoomKey], 1);
    if(sparse) dispatch(init,weights,@[layers,slack],1);
    dispatch(init, seed, @[ key, recipes, smears, table ], recipes.length / 48);
    checked(init);
    for (unsigned first = 0; first < rows; first += slab)
        @autoreleasepool {
            unsigned nrows = std::min(slab, rows - first), nc = nrows * columns, sitesN = (nrows + 1) * (columns + 1), nt = nrows / 16 * tiles,
                     triangles = nt * 1024;
            auto radius = [&](unsigned row, int which) {
                float r = ((float *)radii.contents)[2 * row], e = ((float *)limits.contents)[which];
                return r >= joinRadius ? r : e + (joinRadius - e) * (r - startRadius) / (joinRadius - startRadius);
            };
            Band param = {first, nrows, columns, tiles, radius(first, 0) * .999998f - 2.f, radius(first + nrows, 1) + 2.f, startRadius, joinRadius, rowsPerFloor};
            auto edges = static_cast<float *>(intervals.contents);
            for (unsigned begin=0,k=0;begin<nrows;begin+=rowsPerFloor,k++) {
                edges[2*k] = radius(first+begin,0)*.999998f-2.f;
                edges[2*k+1] = radius(first+std::min(begin+rowsPerFloor,nrows),1)+2.f;
            }
            auto band = [gpu newBufferWithBytes:&param length:sizeof(param) options:MTLResourceStorageModeShared];
            std::fill_n((int *)floors.contents, columns*partitions, 512);
            *(uint32_t *)counter.contents = 0;
            auto cmd = [queue commandBuffer];
            if (sparse) dispatch(cmd, floorPipe, @[ depth, cam, angles, band, floors, intervals ], 960 * 540);
            else dispatch(cmd, floorPipe, @[ depth, cam, angles, band, floors ], 960 * 540);
            dispatch(cmd, sites, @[ radii, bearings, cam, band, floors, active, zeroArg, counter, ids, xz, cuts ], sitesN);
            checked(cmd);
            auto broad = *(uint32_t *)counter.contents;
            tested += broad;
            if (!broad) {
                slabVertices.push_back(0);
                continue;
            }
            cmd = [queue commandBuffer];
            if(sparse) {
                zero(cmd,hashTable,255);
                dispatch(cmd,aquifers,@[xz,hashTable,tableMask,owners],broad);
                zero(cmd,latticeTable,255);
                zero(cmd,bottom,255);
                zero(cmd,cornerCount);
                dispatch(cmd,intern,@[xz,latticeTable,latticeMask,latticeOwners],broad*4);
                dispatch(cmd,sourcesPipe,@[xz,ids,cuts,latticeOwners,cornerIndices,bottom,cornerJobs,cornerCount],broad*4);
                dispatch(cmd,workSize,@[cornerCount,zeroArg],1);
                indirect(cmd,body,@[xz,table,layers,bottom,bodyUpper,slack,cornerJobs,cornerCount,terms],cornerCount,1);
                zero(cmd,cornerCount);
                dispatch(cmd,waterTasks,@[xz,owners,latticeTable,latticeMask,terms,fluidUpper,waterJobs,cornerCount],broad*9);
                dispatch(cmd,workSize,@[cornerCount,zeroArg],1);
                indirect(cmd,water,@[xz,table,layers,fluidUpper,waterJobs,cornerCount],cornerCount,1);
            } else {
                dispatch(cmd,body,@[xz,table,layers,cuts,bodyUpper],broad*4);
                dispatch(cmd,water,@[xz,table,layers,cuts,fluidUpper],broad*9);
            }
            dispatch(cmd, upper, @[ ids, bodyUpper, fluidUpper, top, bounds,owners,sparse?oneArg:zeroArg,cornerIndices,cuts ], broad);
            dispatch(cmd, cellsPipe, @[ floors, top, active, band ], nc);
            zero(cmd, counter);
            dispatch(cmd, sites, @[ radii, bearings, cam, band, floors, active, oneArg, counter, ids, xz, cuts ], sitesN);
            checked(cmd);
            unsigned queries = *(uint32_t *)counter.contents;
            queried += queries;
            if (!queries) {
                slabVertices.push_back(0);
                continue;
            }
            for (unsigned off = 0; off < queries; off += cap)
                @autoreleasepool {
                    unsigned n = std::min(cap, queries - off);
                    auto pass = [queue commandBuffer];
                    auto blit = [pass blitCommandEncoder];
                    [blit copyFromBuffer:xz sourceOffset:size_t(off) * 8 toBuffer:batch destinationOffset:0 size:n * 8];
                    [blit endEncoding];
                    if (sparse) {
                        auto startIndex=num(off);
                        dispatch(pass,reuseColumns,@[batch,table,layers,col,ids,startIndex,cornerIndices,terms],n*4);
                        zero(pass,args);
                        zero(pass,knotTable,255);
                        zero(pass,knotFlags);
                        dispatch(pass,intern,@[batch,knotTable,knotMask,knotOwners],n*4);
                        NSArray *requests=@[batch,knotOwners,knotFlags,knotJobs,ids,startIndex,bounds,extra,args];
                        NSArray *samples=@[batch,table,layers,col,knots,knotJobs,args];
                        if(plan) {
                            auto siteCount=num(n*4);
                            dispatch(pass,buildAxes,@[table,layers,axes,plan,batch,siteCount],n*4+26,program.layers);
                            samples=[samples arrayByAddingObjectsFromArray:@[axes,siteCount]];
                        }
                        NSArray *probes=@[batch,table,layers,knots,ids,startIndex,bounds,key,wet,retry,args,fluidCells,gridJobs,extra,knotOwners,fallback];
                        dispatch(pass,request,[requests arrayByAddingObject:zeroArg],n*4,5);
                        dispatch(pass,workSize,@[args,firstWord],1);
                        indirect(pass,firstKnots,[samples arrayByAddingObject:zeroArg],args,firstKnotsCount+1);
                        dispatch(pass,probe,[probes arrayByAddingObject:zeroArg],n);
                        dispatch(pass,extraSize,@[args],1);
                        indirect(pass,request,[requests arrayByAddingObject:oneArg],args,extraCount+1);
                        dispatch(pass,workSize,@[args,nextWord],1);
                        indirect(pass,firstKnots,[samples arrayByAddingObject:oneArg],args,extraKnotsCount+1);
                        indirect(pass,probe,[probes arrayByAddingObject:oneArg],args,extraCount+4);
                        dispatch(pass,workSize,@[args,gridWord],1);
                        zero(pass,hashTable,255);
                        indirect(pass,gridIntern,@[batch,gridJobs,args,hashTable,tableMask,gridOwners,uniqueGrid],args,gridCount+1);
                        dispatch(pass,workSize,@[args,uniqueWord],1);
                        indirect(pass,sampleGrid,@[batch,table,layers,uniqueGrid,args,grid],args,uniqueGridCount+1);
                        indirect(pass,gridScatter,@[gridJobs,args,gridOwners,grid],args,gridCount+1);
                        dispatch(pass,sampleCells,@[batch,table,layers,grid,fluidCells,wet],n*12);
                        dispatch(pass,sea,@[batch,table,layers,knots,fluidCells,wet,retry,args,knotOwners],n);
                        // Reuse the temporary high-column list as the fallback XY list.
                        dispatch(pass,highSize,@[args],1);
                        indirect(pass,pressure,@[batch,table,layers,ids,startIndex,bounds,key,fallback,wet,retry,args],args,40);
                        dispatch(pass,prepare,@[batch,fallback,retry,args],(n+31)&~31u);
                        indirect(pass,cols,@[fallback,table,layers,col],args,1);
                        indirect(pass,corners,@[fallback,table,layers,col,knots],args,4);
                        indirect(pass,surface,@[fallback,knots,solid],args,7);
                        indirect(pass,gridPipe,@[fallback,table,layers,grid],args,10);
                        indirect(pass,fluid,@[fallback,table,layers,grid,fluidCells,key],args,13);
                        indirect(pass,wetPipe,@[fallback,table,layers,knots,grid,fluidCells,solid,resolved],args,7);
                        dispatch(pass,restore,@[args,retry,resolved,wet],n);
                    } else {
                        dispatch(pass, cols, @[ batch, table, layers, col ], n * 4);
                        dispatch(pass, corners, @[ batch, table, layers, col, knots ], n * 4, 49);
                        dispatch(pass, surface, @[ batch, knots, solid ], n);
                        dispatch(pass, gridPipe, @[ batch, table, layers, grid ], n, 345);
                        dispatch(pass, fluid, @[ batch, table, layers, grid, fluidCells, key ], n, 144);
                        dispatch(pass, wetPipe, @[ batch, table, layers, knots, grid, fluidCells, solid, wet ], n);
                    }
                    NSArray *materialInputs = @[batch, table, layers, wet, tree, palette, material];
                    if (nearBand) materialInputs = [materialInputs arrayByAddingObject:zoomKey];
                    dispatch(pass, mat, materialInputs, n);
                    dispatch(pass, scatter, @[ material, ids, num(off), attrs ], n);
                    checked(pass);
                    if (sparse) {
                        retried+=*(uint32_t*)args.contents;
                        extended+=((uint32_t*)args.contents)[extraCount];
                        gridSamples+=((uint32_t*)args.contents)[gridCount];
                    }
                }
            cmd = [queue commandBuffer];
            dispatch(cmd, origins, @[ radii, bearings, cam, band, tileData ], nt);
            dispatch(cmd, geometry, @[ radii, bearings, cam, band, active, attrs, atlas, tileData, vertices, positions, eye ], triangles / 2);
            auto span=static_cast<uint32_t *>(rasterRows.contents);
            span[0]=sparse?540:0;
            span[1]=sparse?0:540;
            if(sparse) {
                dispatch(cmd,members,@[active,band,local,counts],nt*32);
                dispatch(cmd,scan,@[counts,offsets,num(nt)],1);
                dispatch(cmd,pack,@[local,offsets,positions,packed,cellIds,matrices,rasterRows],triangles/2);
            }
            checked(cmd);
            unsigned candidates=sparse?2*static_cast<const uint32_t *>(offsets.contents)[nt]:triangles;
            if(!candidates || span[0]>=span[1]) {
                slabVertices.push_back(0);
                continue;
            }
            raster.hits(sparse?packed:positions,candidates,hits,depth,span[0],span[1]);
            unsigned pixels=17*960*(span[1]-span[0]);
            rasterTriangles+=candidates;
            readPixels+=pixels;
            cmd = [queue commandBuffer];
            zero(cmd, keep);
            if(sparse) dispatch(cmd,visible,@[hits,keep,num(candidates),cellIds],pixels);
            else dispatch(cmd, mark, @[ hits, keep, num(triangles) ], pixels);
            dispatch(cmd, tileCounts, @[ keep, counts ], nt);
            dispatch(cmd, scan, @[ counts, offsets, num(nt) ], 1);
            checked(cmd);
            unsigned count = ((unsigned *)offsets.contents)[nt];
            slabVertices.push_back(count);
            if (!count)
                continue;
            auto output = buffer(size_t(count) * 28, true), ranges = buffer(nt * 20, true);
            cmd = [queue commandBuffer];
            dispatch(cmd, compact, @[ keep, offsets, vertices, output, tileData, ranges ], nt);
            checked(cmd);
            if (!currentDepth) raster.upload(output, ranges);
            result.push_back({ranges, output});
            stored += count;
            for (unsigned i = 0; i < nt; i++)
                if (((int32_t *)ranges.contents)[i * 5 + 4])
                    draws++;
            if (!currentDepth) std::cerr << first + nrows << "/" << rows << " rows " << queries << " columns " << count / 3 << " retained triangles\n";
        }
    double ready = seconds(start);
    std::ostringstream metrics;
    metrics << std::setprecision(9) << "{\"device\":\"" << gpu.name.UTF8String << "\",\"seed\":" << world << ",\"rows\":" << rows
              << ",\"angular_cells\":" << columns << ",\"broad_columns\":" << tested << ",\"exact_columns\":" << queried
              << ",\"pipeline_s\":" << compileTime << ",\"pipeline_wait_s\":" << waitSeconds
              << ",\"visibility_triangles\":" << rasterTriangles << ",\"read_pixels\":" << readPixels << ",\"extended_columns\":" << extended << ",\"grid_samples\":" << gridSamples << ",\"full_retries\":" << retried << ",\"triangles\":" << stored / 3 << ",\"draw_ranges\":" << draws << ",\"setup_s\":" << setup << (currentDepth?",\"seed_to_buffers_s\":":",\"seed_to_drawable_s\":") << ready
              << (currentDepth?",\"setup_and_buffers_s\":":",\"process_to_drawable_s\":") << ready + setup << ",\"slab_vertices\":[";
    for (size_t i = 0; i < slabVertices.size(); i++)
        metrics << (i ? "," : "") << slabVertices[i];
    metrics << "]}\n";
    return {std::move(result),metrics.str()};
}

static Output generate(id<MTLDevice> gpu, NSString *graph, NSString *view, NSString *src, uint64_t world, NSString *nearSource, Buffer currentDepth, bool sparse, const AxisProgram &program={}) {
    Pipelines pipelines(gpu,graph,src,nearSource,sparse,program);
    return pipelines.generate(view,world,currentDepth,pipelines.compileSeconds());
}
} // namespace horizon
