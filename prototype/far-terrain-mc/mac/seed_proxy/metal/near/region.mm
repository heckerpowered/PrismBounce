#include "metal_host.h"
#include <array>
#include <cstring>
#include <cmath>
#include <map>
#include <memory>
#include <string>
#include <iomanip>
namespace palette {
#include "region_palette.h"
}
#include "region_occlusion.h"
#include "region_rays.h"
#include "region_pack.h"
#include "region_pages.h"
#ifdef FAR_HORIZON
#include "region_horizon.h"
#endif

// Called after the command buffer completed. The oldest available pages
// served this round first. Retired snapshots then join the back of the queue.
static void recycleWriterPages(uint32_t *state,uint32_t capacity) {
    uint32_t issued=state[WriterLive];
    uint32_t reused=std::min(issued,state[WriterHighWater])-state[WriterPriorLive];
    state[WriterHead]=(state[WriterHead]+reused)%capacity;
    state[WriterHighWater]=std::max(state[WriterHighWater],issued);
    state[WriterLive]=state[WriterPriorLive]=issued-state[WriterRetired];
    state[WriterRetired]=0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        try {
            if (argc != 9 && argc != 11)
                throw std::runtime_error("usage: region graph near-sources assets view seed output region-sources diagnostics [ray-input ray-only]");
            unsigned options=std::stoul(argv[8]);
            bool diagnostics=options&1, parallel=options&2, direct=options&4;
            bool rays=argc==11, rayOnly=rays && std::string(argv[10])=="1";
            auto begin=Clock::now();
            struct Stage { double gpu=0, wall=0; uint32_t submits=0; };
            std::map<std::string, Stage> stages;
            auto last = begin;
            auto stamp = [&](const char *name, id<MTLCommandBuffer> cmd=nil) {
                Stage &stage = stages[name];
                if (cmd) {
                    try {
                        checked(cmd);
                    } catch(const std::exception &failure) {
                        throw std::runtime_error(std::string(name)+": "+failure.what());
                    }
                    stage.gpu+=cmd.GPUEndTime-cmd.GPUStartTime;
                    ++stage.submits;
                }
                stage.wall+=seconds(last);
                last=Clock::now();
            };
            auto gpu = MTLCreateSystemDefaultDevice();
            if (!gpu) throw std::runtime_error("No Metal device");
            NSError *error = nil;
            NSString *graph = @(argv[1]), *near = @(argv[2]), *assets = @(argv[3]), *view = @(argv[4]), *root = @(argv[6]), *source = @(argv[7]);
            // Sample after large allocations. This is Metal allocation
            // accounting, not system residency or an OpenGL measurement.
            uint64_t sampledBytes=0;
            auto saveTimes = [&]() {
                std::ofstream timing([root stringByAppendingPathComponent:@"timings.csv"].fileSystemRepresentation);
                timing << "stage,command_buffers,metal_ms,wall_ms\n" << std::setprecision(10);
                for (auto &[name,t] : stages)
                    timing << name << ',' << t.submits << ',' << 1000*t.gpu << ',' << 1000*t.wall << '\n';
                timing.close();
                if(!timing) throw std::runtime_error("Timing output failed");
                std::ofstream memory([root stringByAppendingPathComponent:@"allocation.bin"].fileSystemRepresentation,std::ios::binary);
                memory.write(reinterpret_cast<const char *>(&sampledBytes),sizeof(sampledBytes));
                memory.close();
                if(!memory) throw std::runtime_error("Allocation output failed");
            };
            auto code = [NSMutableArray new];
            auto append = [&](NSString *dir, NSString *name) {
                auto text = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:name] encoding:NSUTF8StringEncoding error:&error];
                if (!text) throw std::runtime_error(error.localizedDescription.UTF8String);
                [code addObject:text];
            };
            append(graph, @"surface.metal");
            // A compact constant lookup keeps registry queries out of the
            // per-column loop, including for states with unusual support faces.
            auto placement=[NSData dataWithContentsOfFile:[assets stringByAppendingPathComponent:@"placement.bin"]];
            auto growth=[NSData dataWithContentsOfFile:[assets stringByAppendingPathComponent:@"growth.bin"]];
            auto modelFlags=[NSData dataWithContentsOfFile:[assets stringByAppendingPathComponent:@"model-flags.bin"]];
            uint32_t states=uint32_t(modelFlags.length/sizeof(uint16_t));
            if (growth.length!=placement.length/2 || placement.length%2 || placement.length/2<=palette::GlowLichen || placement.length/2>256 || modelFlags.length%2 || states<palette::BaseModelCount || states>16384)
                throw std::runtime_error("Regenerate block placement flags with RegionModels");
            // Never interpret a model table from an older byte palette.
            auto manifest=[NSData dataWithContentsOfFile:[assets stringByAppendingPathComponent:@"palette.bin"]];
            std::array<uint32_t,6> expected={palette::Wildflowers,palette::PinkPetals,palette::PoplarLog,palette::GlowLichen,palette::BaseModelCount,states};
            if(manifest.length!=sizeof(expected) || std::memcmp(manifest.bytes,expected.data(),manifest.length)) throw std::runtime_error("Regenerate region assets for this block palette");
            auto flags=static_cast<const uint16_t *>(placement.bytes);
            auto pile=[NSData dataWithContentsOfFile:[assets stringByAppendingPathComponent:@"pile-models.bin"]];
            if(pile.length!=5*sizeof(uint16_t)) throw std::runtime_error("Invalid village pile models");
            auto table=[NSMutableString stringWithString:@"constant ushort pile_models[] = {"];
            for(size_t k=0;k<5;k++) {
                auto model=static_cast<const uint16_t *>(pile.bytes)[k];
                if(model>=states) throw std::runtime_error("Invalid village pile model");
                [table appendFormat:@"%u,",unsigned(model)];
            }
            [table appendString:@"};\nconstant ushort placement_flags[] = {"];
            for (size_t state=0;state<placement.length/2;state++) [table appendFormat:@"%u,",unsigned(flags[state])];
            auto growthFlags=static_cast<const uint8_t *>(growth.bytes);
            [table appendString:@"};\nconstant uchar growth_flags[]={"];
            for(size_t state=0;state<growth.length;state++) [table appendFormat:@"%u,",unsigned(growthFlags[state])];
            [table appendFormat:@"};\nconstant uint StateCount=%uu;\nconstant ushort model_flags[]={",states];
            flags=static_cast<const uint16_t *>(modelFlags.bytes);
            for (uint32_t state=0;state<states;state++) [table appendFormat:@"%u,",unsigned(flags[state])];
            auto support=[NSData dataWithContentsOfFile:[assets stringByAppendingPathComponent:@"support-top.bin"]];
            if(support.length!=states) throw std::runtime_error("Invalid face support table");
            auto sturdy=static_cast<const uint8_t *>(support.bytes);
            [table appendString:@"};\nconstant uchar sturdy_top[]={"];
            for(uint32_t state=0;state<states;state++) [table appendFormat:@"%u,",unsigned(sturdy[state])];
            auto supportFlags=[NSData dataWithContentsOfFile:[assets stringByAppendingPathComponent:@"feature-support.bin"]];
            if(supportFlags.length!=states) throw std::runtime_error("Invalid feature support table");
            [table appendString:@"};\nconstant uchar feature_support[]={"];
            for(uint32_t state=0;state<states;state++) [table appendFormat:@"%u,",unsigned(static_cast<const uint8_t *>(supportFlags.bytes)[state])];
            auto structureFlags=[NSData dataWithContentsOfFile:[assets stringByAppendingPathComponent:@"structure-support.bin"]];
            if(structureFlags.length!=states) throw std::runtime_error("Invalid structure support table");
            [table appendString:@"};\nconstant uchar structure_support[]={"];
            for(uint32_t state=0;state<states;state++) [table appendFormat:@"%u,",unsigned(static_cast<const uint8_t *>(structureFlags.bytes)[state])];
            auto snow=[NSData dataWithContentsOfFile:[assets stringByAppendingPathComponent:@"support-snow.bin"]];
            if(snow.length!=states) throw std::runtime_error("Invalid snow support table");
            [table appendString:@"};\nconstant uchar supports_snow[]={"];
            for(uint32_t state=0;state<states;state++) [table appendFormat:@"%u,",unsigned(static_cast<const uint8_t *>(snow.bytes)[state])];
            [table appendString:@"};"];
            auto well=[NSData dataWithContentsOfFile:[assets stringByAppendingPathComponent:@"well.bin"]];
            if(well.length!=3*sizeof(uint16_t)+7*25) throw std::runtime_error("Invalid desert well template");
            auto wellModels=static_cast<const uint16_t *>(well.bytes);
            if(wellModels[0]>=placement.length/2 || wellModels[1]>=states || wellModels[2]>=states) throw std::runtime_error("Invalid desert well models");
            [table appendFormat:@"\nconstant uchar well_sand=%u;\nconstant ushort well_sand_model=%u,well_slab_model=%u;\nconstant uchar well_cells[]={",unsigned(wellModels[0]),unsigned(wellModels[1]),unsigned(wellModels[2])];
            auto wellCells=reinterpret_cast<const uint8_t *>(wellModels+3);
            for(int i=0;i<7*25;i++) [table appendFormat:@"%u,",unsigned(wellCells[i])];
            [table appendString:@"};"];
            [code addObject:table];
            for (NSString *name in @[@"grove_placement.metal", @"biome_zoom.metal", @"block_model_faces.metal", @"geometry_probe.metal"]) append(near, name);
            NSUInteger firstAxisSource=code.count;
            append(source,@"region_pages.h");
            NSString *axisSource=nil;
            id<MTLBuffer> axisPlan=nil;
            if([[NSFileManager defaultManager] fileExistsAtPath:[root stringByAppendingPathComponent:@"axis-plan.bin"]]) {
                [code addObject:@"#define REGION_LATTICE 1"];
                append(source,@"region_lattice.metal");
                append(root,@"region_corner.metal");
                auto pieces=[code subarrayWithRange:NSMakeRange(firstAxisSource,code.count-firstAxisSource)];
                axisSource=[pieces componentsJoinedByString:@"\n"];
            }
            for (NSString *name in @[@"region_camps.metal",@"region_city.metal",@"region_trials.metal",@"region_village.metal", @"region_palette.h", @"region_surface.metal", @"region_climate.metal", @"region_materials.metal", @"region_pillars.metal",@"region_writers.metal", @"region_portals.metal", @"region_monuments.metal", @"region_carvers.metal", @"region_plants.metal", @"region_tree_order.metal", @"region_features.metal", @"region_poplar.metal", @"region_azalea.metal", @"region_lush.metal", @"region_pale.metal", @"region_buildings.metal", @"region_shipwrecks.metal", @"region_temples.metal", @"region_igloos.metal", @"region_reefs.metal",@"region_aquatic.metal", @"region_jungle.metal",@"region_speleothems.metal", @"region_mangroves.metal", @"region_lakes.metal", @"region_icebergs.metal", @"region_geodes.metal", @"region_rooms.metal", @"region_mines.metal", @"region_deposits.metal", @"region_springs.metal",@"region_lichen.metal", @"region_projection.metal", @"region_visibility.metal", @"region_light.metal", @"region_mesh.metal"]) append(source, name);
            if(direct) append(source,@"region_pack.metal");
            if(rays) {
                append(source,@"region_rays.metal");
                append(source,@"region_reconnect.metal");
                append(source,@"region_reservoir.metal");
                append(source,@"region_replay.metal");
            }
            auto opts = [MTLCompileOptions new];
            opts.mathMode = MTLMathModeSafe;
            opts.mathFloatingPointFunctions = MTLMathFloatingPointFunctionsPrecise;
            auto lib = [gpu newLibraryWithSource:[code componentsJoinedByString:@"\n"] options:opts error:&error];
            if (!lib) throw std::runtime_error(error.localizedDescription.UTF8String);
            stamp("library");
            // Keep the Metal callback independent of the command recorder.
            // An early exception can unwind this function while the compiler
            // still holds the pending result.
            struct Compilation {
                dispatch_semaphore_t done=dispatch_semaphore_create(0);
                id<MTLComputePipelineState> pipeline=nil;
                NSError *failure=nil;
            };
            std::map<std::string,std::shared_ptr<Compilation>> pending;
            auto pipes = [NSMutableDictionary new];
            auto prepare = [&](NSString *name) {
                if(pipes[name] || pending.contains(name.UTF8String)) return;
                auto fn=[lib newFunctionWithName:name];
                if(!fn) throw std::runtime_error(name.UTF8String);
                auto request=std::make_shared<Compilation>();
                pending.emplace(name.UTF8String,request);
                [gpu newComputePipelineStateWithFunction:fn completionHandler:^(id<MTLComputePipelineState> pipeline,NSError *failure) {
                    request->pipeline=pipeline;
                    request->failure=failure;
                    dispatch_semaphore_signal(request->done);
                }];
            };
            auto pipe = [&](NSString *name) -> id<MTLComputePipelineState> {
                if(!pipes[name]) {
                    auto started=Clock::now();
                    prepare(name);
                    auto request=pending.at(name.UTF8String);
                    dispatch_semaphore_wait(request->done,DISPATCH_TIME_FOREVER);
                    if(!request->pipeline) {
                        auto reason=request->failure.localizedDescription ?: @"Metal compilation failed";
                        throw std::runtime_error(std::string(name.UTF8String)+": "+reason.UTF8String);
                    }
                    pipes[name]=request->pipeline;
                    pending.erase(name.UTF8String);
                    // Count only time the submitter actually spent waiting.
                    double elapsed=seconds(started);
                    stages[std::string("pipeline.")+name.UTF8String].wall+=elapsed;
                    last+=std::chrono::duration_cast<Clock::duration>(std::chrono::duration<double>(elapsed));
                }
                return pipes[name];
            };
            auto mem = [&](size_t n) {
                auto b = [gpu newBufferWithLength:n options:MTLResourceStorageModeShared];
                if(!b) throw std::runtime_error("Cannot allocate "+std::to_string(n)+" bytes in one Metal buffer (limit "+std::to_string(gpu.maxBufferLength)+")");
                if(n>=(1u<<20)) sampledBytes=std::max<uint64_t>(sampledBytes,gpu.currentAllocatedSize);
                return b;
            };
            auto val = [&](auto x) { return [gpu newBufferWithBytes:&x length:sizeof(x) options:MTLResourceStorageModeShared]; };
            auto data = [&](NSString *dir, NSString *name) { return load(gpu, [dir stringByAppendingPathComponent:name]); };
            auto write = [&](NSString *name, id<MTLBuffer> b) {
                std::ofstream out([root stringByAppendingPathComponent:name].fileSystemRepresentation, std::ios::binary);
                out.write((const char *)b.contents, b.length);
                out.close();
                if (!out) throw std::runtime_error("Region output failed");
            };
            auto queue = [gpu newCommandQueue];
            auto scan=[&](auto &self,id<MTLCommandBuffer> cmd,id<MTLBuffer> output,uint32_t length)->void {
                auto scanGroups=pipe(@"region_scan"),scanAdd=pipe(@"region_scan_add");
                uint32_t scanWidth=scanGroups.threadExecutionWidth;
                if(scanWidth<2) throw std::runtime_error("Unsupported SIMD width for prefix sum");
                uint32_t groups=(length+scanWidth-1)/scanWidth;
                auto totals=mem(size_t(groups+1)*8);
                dispatch(cmd,scanGroups,@[output,totals,val(length)],groups*scanWidth);
                if(groups==1) return;
                self(self,cmd,totals,groups);
                dispatch(cmd,scanAdd,@[output,totals,val(length),val(scanWidth)],length+1);
            };
#ifdef FAR_HORIZON
            std::future<horizon::Pipelines> pendingHorizon;
#endif
            MeshStream meshStream{};
            id<MTLBuffer> liveDepth=nil, boundedDepth=nil;
            uint32_t proposed=0, fallback=0;
            @autoreleasepool {
                auto chunks = data(root, @"chunks.bin"), tiles = data(root, @"lookup.bin"), domain = data(root, @"domain.bin"), far = data(root, @"far.bin"), writers = data(root, @"writers.bin");
                auto recipes = data(graph, @"recipes.bin"), smears = data(graph, @"smears.bin"), layers = data(graph, @"layers.bin"), tree = data(graph, @"tree.bin");
                auto world = val(uint64_t(std::stoull(argv[5]))), zoom = mem(8), oct = mem(smears.length/8*288);
                auto size = (int *)domain.contents;
                if(chunks.length/8>INT32_MAX/(256*12)) throw std::runtime_error("Carving exceeds the signed word index range");
                uint32_t n = chunks.length/8, columns = 256*n;
                if (!n || chunks.length != 8*n || domain.length != 16 || size[2]<=0 || size[3]<=0 || tiles.length!=size_t(size[2])*size[3]*4 || far.length!=n || writers.length!=n)
                    throw std::runtime_error("Invalid region domain");
                if(size_t(columns)*ColumnBytes>gpu.maxBufferLength) throw std::runtime_error("Terrain columns exceed the Metal buffer limit");
                auto quarts = mem(n*1536), cols = mem(size_t(columns)*ColumnBytes);
                auto init = [queue commandBuffer];
                auto clear = [init blitCommandEncoder];
                [clear fillBuffer:cols range:NSMakeRange(0, cols.length) value:0];
                [clear endEncoding];
                dispatch(init, pipe(@"world_zoom_seed"), @[world,zoom], 1);
                dispatch(init, pipe(@"seed_octaves"), @[world,recipes,smears,oct], recipes.length/48);
                stamp("seed",init);
                // Allocate density pages only for chunks intersecting a structure.
                uint32_t structurePages=std::max(1024u,n);
                auto citySlices=mem(size_t(n)*144),cityPages=mem(size_t(structurePages)*32*12);
                auto cityOverflow=val(std::array<uint32_t,3>{0,0,structurePages});
                struct TemplateSet {
                    id<MTLBuffer> grid,pools,pieces;
                    NSString *prefix;
                    uint32_t sites;
                };
                auto claimed=mem(n*4);
                auto villagePages=mem(n*4),pageCount=val(std::array<uint32_t,2>{});
                auto rigidLayout=[&](int spacing,int maxPieces,NSString *table,NSString *sites,NSString *slices,NSString *dump,const char *stage,bool retain) -> TemplateSet {
                    @autoreleasepool {
                        auto cell=[&](int k) { return k>=0?k/spacing:-1-((-1-k)/spacing); };
                        int left=cell(size[0]-10),top=cell(size[1]-10);
                        int nx=cell(size[0]+size[2]+9)-left+1,nz=cell(size[1]+size[3]+9)-top+1;
                        auto grid=val(std::array<int,4>{left,top,nx,nz});
                        auto pools=data(assets,table);
                        auto buffer=mem(size_t(nx)*nz*(16+maxPieces*80));
                        auto starts=[queue commandBuffer];
                        auto arrange=pipe(sites);
                        dispatch(starts,arrange,@[world,grid,pools,oct,layers,tree,buffer,cityOverflow],nx*nz*arrange.threadExecutionWidth);
                        NSArray *args=@[chunks,grid,buffer,citySlices,cityOverflow,cityPages];
                        if(retain) args=[args arrayByAddingObjectsFromArray:@[villagePages,claimed,pageCount]];
                        dispatch(starts,pipe(slices),args,n);
                        stamp(stage,starts);
                        if(*static_cast<uint32_t*>(cityOverflow.contents)) throw std::runtime_error("Structure exceeds layout or density capacity");
                        if(diagnostics) write(dump,buffer);
                        if(retain) return {grid,pools,buffer,@"trial",uint32_t(nx*nz)};
                        return {};
                    }
                };
                rigidLayout(24,384,@"city-pools.bin",@"city_sites",@"city_slices",@"cities.bin","structures",false);
                auto trial=rigidLayout(34,768,@"trial-pools.bin",@"trial_sites",@"trial_slices",@"trials.bin","trial-chambers",true);
                auto gather=[&](NSString *prefix) -> TemplateSet {
                    @autoreleasepool {
                        auto templates=data(assets,[prefix stringByAppendingString:@"-pools.bin"]);
                        if(templates.length<48 || templates.length%16) throw std::runtime_error("Bad template pool layout");
                        auto spec=static_cast<const int32_t *>(templates.contents);
                        int spacing=spec[0],styles=spec[3],radius=spec[6],reach=spec[7];
                        if(spacing<=0 || styles<1 || styles>24 || radius<0 || reach<=0) throw std::runtime_error("Invalid pool placement configuration");
                        auto cell=[spacing](int x) { return x>=0?x/spacing:-1-((-1-x)/spacing); };
                        int x0=cell(size[0]-reach),z0=cell(size[1]-reach);
                        int w=cell(size[0]+size[2]+reach-1)-x0+1,h=cell(size[1]+size[3]+reach-1)-z0+1;
                        uint32_t total=w*h,choices=total*styles;
                        auto grid=val(std::array<int,4>{x0,z0,w,h});
                        auto candidates=mem(choices*16),centers=mem(choices*8),elevation=mem(choices*4);
                        auto villages=mem(size_t(total)*(16+384*80)),active=mem(total*4),found=val(0u);
                        auto values=mem(choices*4*16),corners=mem(choices*4*245*4);
                        auto sample=[queue commandBuffer];
                        dispatch(sample,pipe(@"village_candidates"),@[world,grid,templates,candidates,centers],choices);
                        dispatch(sample,pipe(@"column_graph"),@[centers,oct,layers,values],choices*4);
                        dispatch(sample,pipe(@"corner_graph"),@[centers,oct,layers,values,corners],choices*4,49);
                        dispatch(sample,pipe(@"find_surface"),@[centers,corners,elevation],choices);
                        dispatch(sample,pipe(@"village_starts"),@[world,templates,candidates,centers,elevation,oct,layers,tree,villages,found,active],total);
                        stamp("village-sites",sample);
                        uint32_t valid=*static_cast<const uint32_t *>(found.contents);
                        if(valid) {
                            size_t side=radius*2+1,span=radius*8,count=valid*side*side;
                            auto floors=mem(std::max(size_t(2),valid*span*span*2));
                            auto layout=[queue commandBuffer];
                            if(radius) {
                                auto points=mem(count*8),columnsXZ=mem(count*16),lattice=mem(count*245*4);
                                dispatch(layout,pipe(@"village_queries"),@[templates,villages,active,points],count);
                                dispatch(layout,pipe(@"region_graph"),@[points,oct,layers,columnsXZ],count);
                                dispatch(layout,pipe(@"region_knots"),@[points,oct,layers,columnsXZ,lattice],count,49);
                                dispatch(layout,pipe(@"village_heights"),@[templates,lattice,floors],valid*span*span);
                            }
                            auto arrange=pipe(@"village_layout");
                            dispatch(layout,arrange,@[world,templates,villages,active,floors,cityOverflow],valid*arrange.threadExecutionWidth);
                            dispatch(layout,pipe(@"village_slices"),@[chunks,grid,templates,villages,citySlices,cityOverflow,cityPages],n);
                            dispatch(layout,pipe(@"village_pages"),@[chunks,grid,templates,villages,villagePages,claimed,pageCount],n);
                            stamp("village-layout",layout);
                            if(*static_cast<const uint32_t *>(cityOverflow.contents)) throw std::runtime_error("Structure exceeds layout or density capacity");
                        }
                        if(diagnostics) write([prefix stringByAppendingString:@"s.bin"],villages);
                        return {grid,templates,villages,prefix,total};
                    }
                };
                std::array<TemplateSet,4> poolsInOrder={gather(@"trail"),gather(@"camp"),gather(@"outpost"),gather(@"village")};
                @autoreleasepool {
                    auto ground = [queue commandBuffer];
                    auto profile=data(root,@"climate.bin");
                    if(profile.length<12) throw std::runtime_error("Incomplete climate profile");
                    int extra=static_cast<const int *>(profile.contents)[2];
                    if(extra>8 || profile.length!=12+4*std::max(extra,0)) throw std::runtime_error("Invalid climate profile");
                    dispatch(ground,pipe(@"region_quarts"),@[chunks,oct,layers,tree,quarts,profile],n*16);
                    stamp("biomes",ground);
                }
                // The exact extent of each tile becomes known with its height
                // batch. Directory and water pool have fixed offsets. The mask
                // plane buffer may grow at a batch boundary without rebasing.
                constexpr size_t planeBytes=WaterPageWords*sizeof(uint32_t);
                size_t maxPlanes=std::min<size_t>(gpu.maxBufferLength/planeBytes,UINT32_MAX/planeBytes);
                size_t poolStart=(size_t(n)*OccupancyBytes+planeBytes-1)/planeBytes*WaterPageWords;
                uint32_t reserveSlots=std::max(1024u,(n+1)/2);
                // One counter, one ownership word per slot, then the planes.
                size_t poolEnd=poolStart+1+size_t(reserveSlots)*(1+WaterPageWords);
                size_t firstPlane=(poolEnd+WaterPageWords-1)/WaterPageWords;
                if(firstPlane>maxPlanes) throw std::runtime_error("Occupancy headers exceed the buffer limit");
                id<MTLBuffer> occupancy=nil;
                uint32_t planeCount=uint32_t(firstPlane);
                auto reserve=val(std::array<uint32_t,2>{uint32_t(poolStart),reserveSlots});
                auto waterPages=[&]() {
                    auto pages=static_cast<const uint32_t *>(occupancy.contents)[poolStart];
                    if(pages>>31) throw std::runtime_error("Occupancy water plane pool exhausted");
                    return pages;
                };
                // The argument arrays retain temporary buffers through their
                // autorelease pools. Drain completed phases before allocating
                // the copy-on-write history for tree decoration.
                NSArray<NSString *> *vegetation=@[@"region_canopy",@"region_freeze"];
                id<MTLBuffer> cuts=nil;
                id<MTLBuffer> axes=nil;
                @autoreleasepool {
                    auto carving=mem(size_t(columns)*48);
                    auto carve=[queue commandBuffer];
                    auto maskClear = [carve blitCommandEncoder];
                    [maskClear fillBuffer:carving range:NSMakeRange(0,carving.length) value:0];
                    [maskClear endEncoding];
                    // Table storage scales with the sum of the axis
                    // extents. Use the original graph when an unusually
                    // elongated region would displace the shape buffers.
                    if(axisSource) {
                        axisPlan=data(root,@"axis-plan.bin");
                        if(!axisPlan.length || axisPlan.length%AxisPlanBytes) throw std::runtime_error("Invalid lattice layout");
                        auto entries=static_cast<const int32_t *>(axisPlan.contents);
                        size_t count=axisPlan.length/AxisPlanBytes;
                        for(size_t k=0;k<count;k++) if(uint32_t(entries[k*(AxisPlanBytes/4)])>=layers.length/16) throw std::runtime_error("Lattice noise layer outside graph");
                        size_t sites=4*(size_t(size[2])+size[3]+2)+49;
                        size_t bytes=sites*count*AxisBytes;
                        if(bytes<=gpu.maxBufferLength && bytes<=gpu.recommendedMaxWorkingSetSize/64) {
                            axes=mem(bytes);
                            dispatch(carve,pipe(@"region_axes"),@[oct,layers,domain,axes,axisPlan],sites,count);
                        }
                    }
                    auto sines=data(assets,@"carve-sines.bin");
                    if(sines.length!=65536*sizeof(float)) throw std::runtime_error("Invalid carver angle table");
                    dispatch(carve,pipe(@"carve_sources"),@[world,domain,tiles,cols,carving,sines],(size[2]+16)*(size[3]+16)*LakeLanes,3);
                    for(NSString *name in @[@"region_sites",@"region_quart_sites",@"region_graph",@"region_knots",@"region_roofs",axes?@"region_lattice_knots":@"region_capped_knots",@"region_fluid_grid",@"fluid_cells",@"region_heights",@"region_quarts",@"vein_lattice",@"noise_veins",@"monument_sites",@"portal_sites",@"clay_bands",@"sulfur_sections",@"sulfur_bands",@"region_mesas",@"region_soil",@"region_ice_sheet",@"expose_carved_surface",@"mine_candidates",@"mine_layout",@"mine_height",@"mine_cells",@"igloo_sites",@"temple_sites",@"shipwreck_sites",@"portal_pages",@"mineral_tile_height",@"region_deposits",@"dependent_deposits",@"publish_ores",@"deposit_material",@"region_springs",@"region_lichen"]) prepare(name);
                    for(NSString *name in vegetation) prepare(name);
                    for(NSString *name in @[@"place_lakes",@"geode_sites",@"geode_masks",@"place_geodes",@"place_rooms",@"place_outcrops",@"place_portals",@"underwater_magma",@"place_speleothems",@"large_dripstone"]) prepare(name);
                    stamp("carve",carve);
#ifdef FAR_HORIZON
                    // Compile after submitting the expensive near programs.
                    // The future owns the capture even if generation aborts.
                    horizon::AxisProgram program{axisSource,axisPlan,axisPlan.length/AxisPlanBytes,AxisBytes};
                    pendingHorizon=std::async(std::launch::async,[gpu,graph,root,program,options] {
                        @autoreleasepool {
                            NSString *src=[root stringByAppendingPathComponent:@"horizon-kernels"];
                            return horizon::Pipelines(gpu,graph,src,nil,!(options&8),program);
                        }
                    });
#endif
                    uint32_t groups=columns/32, header=groups*12;
                    auto sizes=mem(size_t(groups+1)*8);
                    auto countCuts=pipe(@"count_cuts"),packCuts=pipe(@"pack_cuts");
                    if(countCuts.threadExecutionWidth!=32 || packCuts.threadExecutionWidth!=32) throw std::runtime_error("Cut packing requires 32 lanes");
                    auto measure=[queue commandBuffer];
                    dispatch(measure,countCuts,@[carving,sizes],columns);
                    scan(scan,measure,sizes,groups);
                    stamp("cut-rows",measure);
                    size_t rows=static_cast<const uint32_t *>(sizes.contents)[2*groups];
                    if(rows>header || rows*32+header>UINT32_MAX) throw std::runtime_error("Cut mask exceeds the word index range");
                    cuts=mem((header+rows*32)*4);
                    auto pack=[queue commandBuffer];
                    dispatch(pack,packCuts,@[carving,sizes,cuts,val(header)],columns);
                    stamp("cut-pack",pack);
                    std::cout<<"carver bytes "<<carving.length<<" packed "<<cuts.length<<std::endl;
                }
                occupancy=mem(std::min(firstPlane+size_t(n)*7,maxPlanes)*1024);
                @autoreleasepool {
                    auto init=[queue commandBuffer];
                    auto clear=[init blitCommandEncoder];
                    [clear fillBuffer:occupancy range:NSMakeRange(poolStart*4,firstPlane*1024-poolStart*4) value:0];
                    [clear endEncoding];
                    stamp("water-pool",init);
                }
                // Bound the temporary lattice even for four disjoint corners
                // per chunk. Only the unique site count crosses to the host.
                constexpr uint32_t batch=4096;
                auto volume=mem(size_t(std::min(batch,n))*256*96);
                auto tally=pipe(@"occupancy_sizes");
                if(tally.threadExecutionWidth!=32) throw std::runtime_error("Occupancy scan needs 32 lanes");
                size_t corners=size_t(size[2]+1)*(size[3]+1);
                if(corners>INT32_MAX) throw std::runtime_error("Corner table exceeds 32-bit indexing");
                for(uint32_t first=0;first<n;first+=batch) {
                    @autoreleasepool {
                        uint32_t count=std::min(n-first,batch);
                        auto lookup=mem(corners*4),sites=mem(size_t(count)*4*8),total=val(0u);
                        auto range=val(std::array<uint32_t,2>{first,first+count});
                        auto enumerate=[queue commandBuffer];
                        dispatch(enumerate,pipe(@"region_sites"),@[tiles,domain,range,lookup,sites,total],corners);
                        stamp("lattice",enumerate);
                        uint32_t m=*static_cast<const uint32_t *>(total.contents);
                        if(m<count || m>count*4) throw std::runtime_error("Invalid lattice corner count");
                        auto points=mem(m*16*8),preliminary=mem(m*16*4);
                        auto trend=mem(m*16*16),knots=mem(m*16*245*4);
                        auto fluidGrid=mem(m*345*2),fluidCells=mem(m*144*16);
                        auto tops=mem(count*4),pageTops=mem(m*4);
                        auto pass=[queue commandBuffer];
                        auto reset=[pass blitCommandEncoder];
                        [reset fillBuffer:pageTops range:NSMakeRange(0,pageTops.length) value:0];
                        [reset endEncoding];
                        dispatch(pass,pipe(@"region_quart_sites"),@[sites,oct,layers,points,preliminary],m*16);
                        dispatch(pass,pipe(@"region_graph"),@[points,oct,layers,trend],m*16);
                        dispatch(pass,pipe(@"region_fluid_grid"),@[sites,oct,layers,domain,lookup,preliminary,fluidGrid],m*345);
                        auto roofs=pipe(@"region_roofs");
                        if(roofs.threadExecutionWidth!=32) throw std::runtime_error("Roof reduction requires a full SIMD group");
                        dispatch(pass,roofs,@[chunks,val(first),domain,lookup,oct,layers,trend,fluidGrid,citySlices,tops,pageTops],count*32);
                        if(axes) dispatch(pass,pipe(@"region_lattice_knots"),@[points,oct,layers,trend,knots,pageTops,domain,axes],m*16,49);
                        else dispatch(pass,pipe(@"region_capped_knots"),@[points,oct,layers,trend,knots,pageTops],m*16,49);
                        dispatch(pass,pipe(@"fluid_cells"),@[sites,oct,layers,fluidGrid,fluidCells,world],m,144);
                        dispatch(pass,pipe(@"region_heights"),@[chunks,oct,layers,knots,fluidGrid,fluidCells,cols,val(first),volume,cuts,citySlices,domain,lookup,tops,cityPages],count*256);
                        auto extents=mem((count+1)*8);
                        dispatch(pass,tally,@[chunks,zoom,domain,tiles,cols,quarts,val(first),cuts,extents,volume],count*32);
                        scan(scan,pass,extents,count);
                        stamp("shape",pass);
                        uint32_t planes=static_cast<const uint32_t *>(extents.contents)[2*count];
                        size_t needed=size_t(planeCount)+planes;
                        if(planes>count*24 || needed>maxPlanes) throw std::runtime_error("Occupancy volume exceeds the buffer limit");
                        auto pack=[queue commandBuffer];
                        if(needed>occupancy.length/1024) {
                            auto expanded=mem(std::min(maxPlanes,std::max(needed,size_t(occupancy.length/1024)*5/4))*1024);
                            auto copy=[pack blitCommandEncoder];
                            [copy copyFromBuffer:occupancy sourceOffset:0 toBuffer:expanded destinationOffset:0 size:size_t(planeCount)*1024];
                            [copy endEncoding];
                            occupancy=expanded;
                        }
                        auto placement=val(std::array<uint32_t,2>{first,planeCount});
                        dispatch(pack,pipe(@"pack_occupancy"),@[volume,extents,placement,occupancy,chunks,world,cuts,reserve],count*256);
                        stamp("volume-pack",pack);
                        planeCount+=planes;
                    }
                }

                volume=nil;
                std::cout<<"occupancy bytes "<<size_t(planeCount)*1024<<" reserved "<<occupancy.length<<" buffer limit "<<gpu.maxBufferLength<<std::endl;
                axes=nil;
                citySlices=nil;
                cityPages=nil;
                auto ground = [queue commandBuffer];
                auto rules=data(assets,@"biomes.bin");
                if (rules.length!=67*40) throw std::runtime_error("Invalid biome rules");
                auto minerals=data(assets,@"minerals.bin");
                auto perm=mem(5*256);
                if(minerals.length!=67*4) throw std::runtime_error("Incompatible ore membership");
                constexpr uint32_t shardSlots=MineralSlots;
                auto veins=mem(size_t((n+63)/64)*shardSlots*4), overflow=val(0u), capacity=val((n+63)/64);
                auto veinClear=[ground blitCommandEncoder];
                [veinClear fillBuffer:veins range:NSMakeRange(0,veins.length) value:255];
                [veinClear endEncoding];
                auto codeBuffer=data(assets,@"surface-rules.bin"),bands=mem(192);
                if(codeBuffer.length<67*16 || codeBuffer.length%16) throw std::runtime_error("Invalid surface program");
                int waves=size[2]+3*(size[3]-1);
                auto portalWaves=mem(size_t(waves)*4);
                auto portalTable=data(assets,@"portal-templates.bin"),portals=mem(size_t(n)*48);
                auto monumentTable=data(assets,@"monument.bin"),monuments=mem(size_t(n)*16),monumentCount=val(0u);
                if(monumentTable.length!=48+68*68*27) throw std::runtime_error("Invalid monument shell");
                auto iglooTable=data(assets,@"igloos.bin"),igloos=mem(size_t(n)*16);
                if(iglooTable.length<5*16 || iglooTable.length%16) throw std::runtime_error("Invalid igloo templates");
                auto templeTable=data(assets,@"temple.bin"),temples=mem(size_t(n)*4),templeCount=val(0u);
                if(templeTable.length<7*16 || templeTable.length%16) throw std::runtime_error("Invalid jungle temple templates");
                auto wreckTable=data(assets,@"shipwrecks.bin"),wrecks=mem(size_t(n)*32);
                if(wreckTable.length<35*16 || wreckTable.length%16) throw std::runtime_error("Invalid wreck templates");
                auto clearPortals=[ground blitCommandEncoder];
                [clearPortals fillBuffer:portals range:NSMakeRange(0,portals.length) value:0];
                [clearPortals fillBuffer:portalWaves range:NSMakeRange(0,portalWaves.length) value:0];
                [clearPortals fillBuffer:monuments range:NSMakeRange(0,monuments.length) value:0];
                [clearPortals fillBuffer:wrecks range:NSMakeRange(0,wrecks.length) value:0];
                [clearPortals fillBuffer:temples range:NSMakeRange(0,temples.length) value:0];
                [clearPortals fillBuffer:igloos range:NSMakeRange(0,igloos.length) value:0];
                [clearPortals endEncoding];
                @autoreleasepool {
                    // Vein interpolation reads only the 25 corners in each
                    // slice of its own tile. Reuse the same lattice batch.
                    auto lattice=mem(size_t(std::min(n,batch))*400*16);
                    for(uint32_t first=0;first<n;first+=batch) {
                        auto start=val(first);
                        uint32_t count=std::min(n-first,batch);
                        dispatch(ground,pipe(@"vein_lattice"),@[chunks,oct,layers,lattice,start],count*400);
                        dispatch(ground,pipe(@"noise_veins"),@[chunks,world,oct,layers,lattice,occupancy,veins,overflow,capacity,cuts,start],count*256);
                    }
                    stamp("noise-minerals",ground);
                    ground=[queue commandBuffer];
                    dispatch(ground,pipe(@"monument_sites"),@[world,chunks,domain,tiles,cols,quarts,occupancy,cuts,monumentTable,monuments,oct,layers,tree,monumentCount],n);
                    dispatch(ground,pipe(@"portal_sites"),@[world,chunks,domain,tiles,cols,quarts,occupancy,cuts,portalTable,portals,portalWaves],n);
                    dispatch(ground,pipe(@"igloo_sites"),@[world,chunks,domain,tiles,cols,quarts,iglooTable,igloos,villagePages,claimed,pageCount],n);
                    dispatch(ground,pipe(@"temple_sites"),@[world,chunks,cols,quarts,templeTable,temples,villagePages,claimed,pageCount,templeCount],n);
                    dispatch(ground,pipe(@"clay_bands"),@[world,bands],1);
                    dispatch(ground,pipe(@"climate_permutations"),@[perm],3);
                    dispatch(ground,pipe(@"region_mesas"),@[chunks,oct,layers,zoom,domain,tiles,cols,quarts,occupancy,cuts],columns);
                    auto sulfurMasks=mem(size_t(n)*16*4);
                    dispatch(ground,pipe(@"sulfur_sections"),@[chunks,domain,tiles,quarts,sulfurMasks],n*16);
                    dispatch(ground,pipe(@"region_soil"),@[chunks,oct,layers,world,zoom,domain,tiles,cols,quarts,codeBuffer,bands,occupancy,cuts,veins,overflow,capacity],columns);
                    dispatch(ground,pipe(@"sulfur_bands"),@[chunks,oct,layers,zoom,domain,tiles,cols,quarts,sulfurMasks,occupancy,veins,overflow,capacity,cuts],columns);
                    dispatch(ground,pipe(@"region_ice_sheet"),@[chunks,oct,layers,world,zoom,domain,tiles,cols,quarts,occupancy,cuts,veins,overflow,capacity,perm],columns);
                    dispatch(ground,pipe(@"expose_carved_surface"),@[cols,occupancy,chunks,domain,tiles,quarts,zoom,veins,overflow,capacity,cuts],columns);
                    dispatch(ground,pipe(@"shipwreck_sites"),@[world,chunks,domain,tiles,cols,quarts,cuts,wreckTable,wrecks,villagePages,claimed,pageCount],n);
                    dispatch(ground,pipe(@"portal_pages"),@[chunks,domain,tiles,portals,villagePages,claimed,pageCount],n);
                    stamp("surface",ground);
                    if(diagnostics) write(@"shipwrecks.bin",wrecks);
                    if(diagnostics) { write(@"portals.bin",portals); write(@"monuments.bin",monuments); }
                }
                waterPages();
                cuts=nil;
                auto emitterY=mem(n*4);
                @autoreleasepool {
                    auto config=data(assets,@"mines.bin");
                    if(config.length!=64) throw std::runtime_error("Invalid mineshaft placement table");
                    auto sample=[queue commandBuffer];
                    auto lights=[sample blitCommandEncoder];
                    [lights fillBuffer:emitterY range:NSMakeRange(0,emitterY.length) value:128];
                    [lights endEncoding];
                    size_t search=size_t(size[2]+16)*(size[3]+16);
                    auto lookup=mem(search*4),sources=mem(search*8),mineCount=val(0u);
                    dispatch(sample,pipe(@"mine_candidates"),@[world,domain,config,lookup,sources,mineCount],search);
                    stamp("mines",sample);
                    uint32_t count=*static_cast<const uint32_t *>(mineCount.contents);
                    if(count) {
                        auto sites=mem(size_t(count)*(32+512*32)),centers=mem(count*8),tops=mem(count*4);
                        auto values=mem(count*4*16),lattice=mem(count*4*245*4);
                        auto layout=[queue commandBuffer];
                        dispatch(layout,pipe(@"mine_layout"),@[world,sources,sites,centers,overflow],count);
                        stamp("mines",layout);
                        if(*static_cast<const uint32_t *>(overflow.contents)) throw std::runtime_error("Mineshaft layout exceeds piece storage");
                        auto shafts=[queue commandBuffer];
                        dispatch(shafts,pipe(@"column_graph"),@[centers,oct,layers,values],count*4);
                        dispatch(shafts,pipe(@"corner_graph"),@[centers,oct,layers,values,lattice],count*4,49);
                        dispatch(shafts,pipe(@"find_surface"),@[centers,lattice,tops],count);
                        dispatch(shafts,pipe(@"mine_height"),@[world,config,sites,tops,oct,layers,tree],count);
                        dispatch(shafts,pipe(@"mine_cells"),@[world,zoom,domain,tiles,cols,quarts,chunks,writers,occupancy,veins,overflow,capacity,config,lookup,sites,emitterY],n);
                        stamp("mines",shafts);
                        if(*static_cast<const uint32_t *>(overflow.contents)) throw std::runtime_error("Mineshaft cells exceed the sparse index");
                        if(diagnostics) write(@"mines.bin",sites);
                    }
                }
                ground=[queue commandBuffer];
                @autoreleasepool {
                    auto highest=mem(size_t(n)*16);
                    auto mineralHeight=pipe(@"mineral_tile_height");
                    dispatch(ground,mineralHeight,@[cols,highest,quarts,minerals,rules],n*mineralHeight.threadExecutionWidth);
                    auto deposits=pipe(@"region_deposits");
                    if(deposits.threadExecutionWidth!=WideDepositLanes) throw std::runtime_error("Stone coverage requires a full 32-lane group");
                    auto depositInputs=@[chunks,world,domain,tiles,cols,veins,writers,occupancy,quarts,zoom,minerals,overflow,capacity,highest];
                    dispatch(ground,deposits,[depositInputs arrayByAddingObject:val(0u)],n*WideDepositLanes,2);
                    dispatch(ground,deposits,[depositInputs arrayByAddingObject:val(uint32_t(WideDeposits))],n*DepositLanes,NarrowDeposits);
                    stamp("deposits",ground);
                    auto dependentOres=pipe(@"dependent_deposits");
                    uint32_t claimSlots=((n+OreClaimTiles-1)/OreClaimTiles)*OreClaimSlots;
                    auto claims=mem(size_t(claimSlots)*4);
                    auto oreActive=mem(n*4), oreJobs=mem(n*4), oreCount=val(0u);
                    uint32_t pendingOre=n;
                    for(int pass=0;;pass++) {
                        if(pass>size[2]+2*(size[3]-1)) throw std::runtime_error("Unstable ore dependencies");
                        ground=[queue commandBuffer];
                        if(pass) dispatch(ground,pipe(@"ore_prepare"),@[claims,chunks,domain,tiles,oreActive],claimSlots);
                        auto reset=[ground blitCommandEncoder];
                        if(!pass) [reset fillBuffer:claims range:NSMakeRange(0,claims.length) value:255];
                        [reset fillBuffer:oreActive range:NSMakeRange(0,oreActive.length) value:0];
                        [reset fillBuffer:oreCount range:NSMakeRange(0,4) value:0];
                        [reset endEncoding];
                        dispatch(ground,dependentOres,@[world,domain,tiles,cols,veins,writers,occupancy,quarts,zoom,minerals,overflow,capacity,chunks,claims,highest,oreJobs,val(uint32_t(pass))],pendingOre);
                        dispatch(ground,pipe(@"ore_readers"),@[claims,chunks,domain,tiles,oreActive,oreJobs,oreCount],claimSlots);
                        stamp("ore-conflicts",ground);
                        if(*static_cast<const uint32_t *>(overflow.contents)) throw std::runtime_error("Mineral sites exceeded the sparse index");
                        pendingOre=*static_cast<const uint32_t *>(oreCount.contents);
                        if(!pendingOre) break;
                    }
                    ground=[queue commandBuffer];
                    dispatch(ground,pipe(@"publish_ores"),@[claims,cols,veins,overflow,capacity],claimSlots);
                    dispatch(ground,deposits,[depositInputs arrayByAddingObject:val(2u)],n*WideDepositLanes,WideDeposits-2);
                    dispatch(ground,pipe(@"deposit_material"),@[cols,veins,overflow,capacity,highest,chunks,domain,tiles],columns);
                    stamp("materials",ground);
                    if(*static_cast<const uint32_t *>(overflow.contents)) throw std::runtime_error("Mineral sites exceeded the sparse index");
                }
                if(diagnostics) { write(@"ground.bin",cols); stamp("dump"); }
                std::cout << gpu.name.UTF8String << " chunks " << n << " columns " << columns << std::endl;
                auto stats = mem(n*16);
                auto flowerOct = mem(288*8), flowerLayers = mem(16*8);
                auto emission=data(assets,@"region-emission.bin");
                if(emission.length!=states) throw std::runtime_error("Invalid block emission table");
                auto countPages=*static_cast<const uint32_t *>(pageCount.contents);
                bool haveTemples=*static_cast<const uint32_t *>(templeCount.contents)!=0;
                if(haveTemples) prepare(@"place_temples");
                if(countPages) prepare(@"place_buildings");
                size_t trialSpan=static_cast<const uint32_t *>(pageCount.contents)[1];
                size_t words=n+size_t(countPages)*(StampHeaderWords+256*SurfaceStampWords)+256*trialSpan;
                if(words>UINT32_MAX) throw std::runtime_error("Too many structure columns");
                id<MTLBuffer> stamps=nil;
                auto villageEvents=mem(std::max(size_t(1),size_t(countPages))*32*16);
                @autoreleasepool {
                    // Neighboring springs use the previous round until the ordered writes converge.
                    auto events0=mem(size_t(n)*GrowthRows*4),events1=mem(size_t(n)*GrowthRows*4);
                    auto changed=val(0u);
                    auto settle = [&](NSString *kernel,NSArray<id<MTLBuffer>> *inputs,const char *label) {
                        auto stage=pipe(kernel);
                        for(int pass=0;;pass++) {
                            if(pass>size[2]+2*(size[3]-1)) throw std::runtime_error("Unstable decoration dependencies");
                            auto cmd=[queue commandBuffer];
                            auto reset=[cmd blitCommandEncoder];
                            if(!pass) [reset fillBuffer:events0 range:NSMakeRange(0,events0.length) value:0];
                            [reset fillBuffer:changed range:NSMakeRange(0,4) value:0];
                            [reset endEncoding];
                            dispatch(cmd,stage,[inputs arrayByAddingObjectsFromArray:@[events0,events1,changed]],n);
                            stamp(label,cmd);
                            std::swap(events0,events1);
                            if(!*static_cast<const uint32_t *>(changed.contents)) break;
                        }
                    };
                    settle(@"region_springs",@[world,zoom,quarts,rules,domain,tiles,cols,chunks,writers,occupancy,veins,overflow,capacity],"springs");
                    auto water=[queue commandBuffer];
                    dispatch(water,pipe(@"publish_springs"),@[cols,occupancy,events0,veins,overflow,capacity,emitterY],n);
                    stamp("springs",water);
                    waterPages();
                    auto pendingStamps=mem(words*4);
                    auto publish=[queue commandBuffer];
                    auto resetPages=[publish blitCommandEncoder];
                    [resetPages fillBuffer:pendingStamps range:NSMakeRange(0,pendingStamps.length) value:0];
                    [resetPages fillBuffer:villageEvents range:NSMakeRange(0,villageEvents.length) value:0];
                    [resetPages endEncoding];
                    if(countPages) dispatch(publish,pipe(@"allocate_stamps"),@[claimed,villagePages,pendingStamps,val(n)],countPages);
                    if(countPages) for (auto &set:poolsInOrder) {
                        if([set.prefix isEqualToString:@"camp"]) {
                            auto cells=data(assets,@"trial-blocks.bin");
                            dispatch(publish,pipe(@"trial_cells"),@[chunks,trial.grid,trial.pools,trial.pieces,cells,villagePages,pendingStamps,cols,occupancy,veins,overflow,capacity,emitterY,emission],countPages*256);
                        }
                        if([set.prefix isEqualToString:@"outpost"]) dispatch(publish,pipe(@"igloo_cells"),@[chunks,igloos,iglooTable,villagePages,cols,occupancy,veins,overflow,capacity,pendingStamps,emitterY,emission],countPages);
                        if([set.prefix isEqualToString:@"village"]) dispatch(publish,pipe(@"shipwreck_cells"),@[chunks,wrecks,wreckTable,villagePages,pendingStamps,occupancy,overflow],countPages*256);
                        auto blocks=data(assets,[set.prefix stringByAppendingString:@"-blocks.bin"]);
                        bool buried=[set.prefix isEqualToString:@"trail"];
                        auto selected=mem(buried?size_t(set.sites)*384*20:20);
                        if(buried) dispatch(publish,pipe(@"trail_gravel"),@[world,set.pools,set.pieces,blocks,selected],set.sites*384);
                        dispatch(publish,pipe(@"village_cells"),@[chunks,set.grid,set.pools,set.pieces,blocks,villagePages,pendingStamps,cols,occupancy,veins,overflow,capacity,emitterY,emission,villageEvents,selected],countPages*256);
                    }
                    if(countPages) {
                        if(haveTemples) dispatch(publish,pipe(@"temple_cells"),@[world,chunks,temples,templeTable,villagePages,pendingStamps,overflow],countPages);
                        dispatch(publish,pipe(@"portal_stairs"),@[domain,tiles,portals,portalTable,pendingStamps,overflow],n);
                        auto stairs=data(assets,@"stairs.bin");
                        if(stairs.length!=states*12) throw std::runtime_error("Invalid stair shape table");
                        auto sizes=mem(size_t(countPages+1)*8);
                        auto measure=pipe(@"stamp_sizes");
                        if(measure.threadExecutionWidth!=32) throw std::runtime_error("Stamp reduction requires 32 lanes");
                        dispatch(publish,measure,@[villagePages,pendingStamps,sizes],countPages*32);
                        scan(scan,publish,sizes,countPages);
                        stamp("growth",publish);
                        if(*static_cast<const uint32_t *>(overflow.contents)) throw std::runtime_error("Growth exceeded the structure page");
                        size_t packedWords=n+size_t(static_cast<const uint32_t *>(sizes.contents)[2*countPages]);
                        if(packedWords>words) throw std::runtime_error("Invalid structure page span");
                        std::cout<<"structure bytes "<<packedWords*4<<" reserved "<<words*4<<std::endl;
                        stamps=mem(packedWords*4);
                        auto join=[queue commandBuffer];
                        auto clear=[join blitCommandEncoder];
                        [clear fillBuffer:stamps range:NSMakeRange(0,stamps.length) value:0];
                        [clear endEncoding];
                        dispatch(join,pipe(@"join_stairs"),@[chunks,domain,tiles,villagePages,stairs,pendingStamps,stamps,sizes,val(n)],countPages*256);
                        stamp("join-stairs",join);
                    } else {
                        stamp("growth",publish);
                        stamps=pendingStamps;
                    }
                    trial={};
                    if(*static_cast<const uint32_t *>(overflow.contents)) throw std::runtime_error("Growth exceeded the sparse index or cover");
                }
                if(diagnostics) write(@"stamps.bin",stamps);
                poolsInOrder={};
                auto features=mem(size_t(n)*FeatureDomainBytes), unhandled=mem(n*16);
                auto decorate=[NSMutableArray new];
                for(NSString *name in vegetation) [decorate addObject:pipe(name)];
                auto monument=*static_cast<const uint32_t *>(monumentCount.contents)?pipe(@"place_monuments"):nil;
                auto info=data(assets,@"states.bin");
                if(info.length!=states*16) throw std::runtime_error("Invalid block state table");
                auto magma=pipe(@"underwater_magma");
                auto lakes=pipe(@"place_lakes"), geodes=pipe(@"place_geodes"), outcrops=pipe(@"place_outcrops"), rooms=pipe(@"place_rooms");
                if(lakes.threadExecutionWidth!=LakeLanes || geodes.threadExecutionWidth!=LakeLanes || rooms.threadExecutionWidth!=LakeLanes || (monument && monument.threadExecutionWidth!=LakeLanes)) throw std::runtime_error("Feature writer requires a full SIMD group");
                auto place=pipe(@"place_portals");
                auto temple=haveTemples?pipe(@"place_temples"):nil;
                auto build=countPages?pipe(@"place_buildings"):nil;
                auto sets=pipe(@"region_feature_sets");
                auto memberships=[queue commandBuffer];
                auto basis=mem(32*128*16), jumps=mem(32*16*32*16);
                dispatch(memberships,pipe(@"spread_jumps"),@[basis],32*128);
                dispatch(memberships,pipe(@"spread_nibbles"),@[basis,jumps],32*16*32);
                constexpr uint32_t spreadBytes=2880*25;
                uint32_t maxWet=parallel?192*1024*1024/spreadBytes:0;
                auto wetSlots=mem(n*4), wetCount=val(0u), cold=mem(n);
                dispatch(memberships,sets,@[quarts,rules,features,wetSlots,wetCount,val(maxWet),cold],n*sets.threadExecutionWidth);
                auto origins=pipe(@"canopy_origins");
                if(origins.threadExecutionWidth!=32) throw std::runtime_error("Expected 32 lanes for biome masks");
                dispatch(memberships,origins,@[chunks,domain,tiles,quarts,rules,features],n*32);
                dispatch(memberships,pipe(@"flower_noise"),@[flowerOct,flowerLayers,world],8);
                if(!rayOnly) { prepare(@"region_mesh");prepare(@"shade_blocks"); }
                auto geodeIndices=mem(n*4),geodeShapes=mem(n*128),geodeCount=val(0u);
                dispatch(memberships,pipe(@"geode_sites"),@[world,chunks,writers,geodeIndices,geodeShapes,geodeCount],n);
                stamp("feature-sets",memberships);
                uint32_t geodeSites=*static_cast<const uint32_t *>(geodeCount.contents);
                size_t geodeRows=size_t(geodeSites)*GeodeRows;
                auto geodeMasks=mem(std::max(size_t(16),geodeRows*16));
                if(geodeRows) {
                    auto masks=pipe(@"geode_masks");
                    if(masks.threadExecutionWidth!=LakeLanes) throw std::runtime_error("Geode masks require 32 lanes");
                    auto prepareGeodes=[queue commandBuffer];
                    dispatch(prepareGeodes,masks,@[geodeShapes,flowerOct,flowerLayers,geodeMasks],geodeRows*LakeLanes);
                    stamp("geode-shapes",prepareGeodes);
                }
                uint32_t wetWriters=std::min(maxWet,*static_cast<const uint32_t *>(wetCount.contents));
                auto spread=mem(std::max(1u,wetWriters)*spreadBytes);
                auto canopy=pipe(@"region_canopy"), freeze=pipe(@"region_freeze"), formations=pipe(@"place_speleothems"), pillars=pipe(@"large_dripstone"), lichen=pipe(@"region_lichen");
                if(canopy.threadExecutionWidth!=32) throw std::runtime_error("Scatter requires full SIMD groups");
                auto runWriters=[&](id<MTLCommandBuffer> pass,int wave,uint32_t threads,NSArray *history) {
                    auto idWave=val(wave);
                    auto lakeInputs=@[world,zoom,domain,tiles,cols,quarts,rules,info,stamps,occupancy,veins,overflow,capacity,emitterY,writers,idWave,chunks];
                    uint32_t jobCount=wave< -1?threads/uint32_t(-1-wave):threads;
                    dispatch(pass,lakes,[lakeInputs arrayByAddingObjectsFromArray:history],jobCount*LakeLanes);
                    auto outcropInputs=@[world,zoom,domain,tiles,cols,quarts,cold,stamps,occupancy,veins,overflow,capacity,emitterY,writers,idWave,chunks];
                    auto outcropArgs=[outcropInputs arrayByAddingObjectsFromArray:history];
                    dispatch(pass,outcrops,[outcropArgs arrayByAddingObject:val(0u)],threads);
                    if(geodeRows) dispatch(pass,geodes,[outcropArgs arrayByAddingObjectsFromArray:@[geodeIndices,geodeShapes,geodeMasks]],jobCount*LakeLanes);
                    dispatch(pass,pillars,[outcropArgs arrayByAddingObject:rules],threads);
                    dispatch(pass,outcrops,[outcropArgs arrayByAddingObject:val(1u)],threads);
                    dispatch(pass,rooms,outcropArgs,jobCount*LakeLanes);
                    if(temple) {
                        auto inputs=@[domain,tiles,cols,stamps,occupancy,veins,overflow,capacity,emitterY,writers,idWave,chunks,temples,templeTable];
                        dispatch(pass,temple,[inputs arrayByAddingObjectsFromArray:history],threads);
                    }
                    if(monument) {
                        auto inputs=@[domain,tiles,cols,monuments,monumentTable,occupancy,veins,overflow,capacity,emitterY,writers,idWave,chunks];
                        dispatch(pass,monument,[inputs arrayByAddingObjectsFromArray:history],jobCount*LakeLanes);
                    }
                    if(wave<0 || static_cast<const uint32_t *>(portalWaves.contents)[wave]) {
                        auto inputs=@[world,zoom,domain,tiles,cols,quarts,rules,perm,portals,portalTable,occupancy,veins,overflow,capacity,emitterY,writers,idWave,chunks];
                        dispatch(pass,place,[inputs arrayByAddingObjectsFromArray:history],threads);
                    }
                    if(build) {
                        auto placementArgs=@[domain,tiles,cols,stamps,occupancy,veins,overflow,capacity,emitterY,writers,idWave,chunks,world,rules,flowerOct,flowerLayers,villageEvents];
                        dispatch(pass,build,[placementArgs arrayByAddingObjectsFromArray:history],jobCount*LakeLanes);
                    }
                    dispatch(pass,outcrops,[outcropArgs arrayByAddingObject:val(2u)],threads);
                    auto magmaInputs=@[world,zoom,domain,tiles,cols,quarts,minerals,info,stamps,occupancy,veins,overflow,capacity,emitterY,writers,idWave,chunks];
                    dispatch(pass,magma,[magmaInputs arrayByAddingObjectsFromArray:history],threads);
                    dispatch(pass,formations,[outcropArgs arrayByAddingObject:rules],threads);
                    auto lichenInputs=@[world,zoom,domain,tiles,cols,quarts,stamps,occupancy,veins,overflow,capacity,emitterY,writers,idWave,chunks];
                    dispatch(pass,lichen,[[lichenInputs arrayByAddingObjectsFromArray:history] arrayByAddingObject:rules],threads);
                    auto inputs=@[world,zoom,domain,tiles,cols,quarts,rules,perm,stats,flowerOct,flowerLayers,features,writers,unhandled,occupancy,veins,overflow,capacity,idWave,chunks,stamps];
                    auto args=[inputs arrayByAddingObjectsFromArray:history];
                    for(id<MTLComputePipelineState> stage in decorate) {
                        auto inputs=args;
                        if(stage==canopy) inputs=[args arrayByAddingObjectsFromArray:@[wetSlots,spread,jumps,emitterY]];
                        if(stage==freeze) inputs=[args arrayByAddingObject:cold];
                        dispatch(pass,stage,inputs,stage==canopy?jobCount*32:threads);
                    }
                };
                // Finish a contiguous prefix of the Z,X writer order at a time.
                // A later writer cannot invalidate a committed predecessor. Its
                // base includes every edit across the previous band boundary.
                // Keep the history budget independent of the visible radius.
                auto checkEdits=[&] {
                    uint32_t error=*static_cast<const uint32_t *>(overflow.contents);
                    if(!error) return;
                    if(error>=512) throw std::runtime_error("Missing structure model for state "+std::to_string(error-512));
                    if(error>=256) throw std::runtime_error("Unsupported underground material "+std::to_string(error-256));
                    if(error==2) throw std::runtime_error("Decoration exhausted the sparse mineral probe budget");
                    throw std::runtime_error("Structure exceeded cover capacity");
                };
                auto adjacent=mem(n*9*4);
                if(parallel) {
                    auto init=[queue commandBuffer];
                    dispatch(init,pipe(@"writer_neighborhood"),@[chunks,domain,tiles,adjacent],9*n);
                    auto reset=[init blitCommandEncoder];
                    [reset fillBuffer:spread range:NSMakeRange(0,spread.length) value:0];
                    [reset endEncoding];
                    stamp("writer-bootstrap",init);
                }
                constexpr uint32_t pageBudget=223+LakeLanes, deepBudget=224;
                enum class BandResult { Published, Capacity, OutOfDomain };
                auto writeBand=[&](uint32_t begin,uint32_t end,uint32_t reserve)->BandResult {
                    @autoreleasepool {
                        // Sorted tiles in adjacent rows can differ by at most
                        // the lookup width plus one, even when there are holes.
                        uint32_t reach=uint32_t(size[2])+1;
                        uint32_t left=begin>reach?begin-reach:0;
                        uint32_t right=std::min(n,end+reach);
                        uint32_t band=end-begin, covered=(right-left)*256;
                        size_t pageLimit=gpu.maxBufferLength/VersionBytes-1;
                        uint32_t reserved=band*LakeLanes;
                        if(pageLimit<reserved || size_t(covered)*9*8>gpu.maxBufferLength) return BandResult::Capacity;
                        // A single writer can touch all nine neighboring chunks.
                        // The last retry still needs space for every column and
                        // every 16-level section, plus one scratch per lane.
                        constexpr size_t oneWriter=9*256;
                        size_t pagesNeeded=std::max(size_t(reserve)*pageBudget,oneWriter+LakeLanes);
                        size_t deepNeeded=std::max(size_t(reserve)*deepBudget,oneWriter*24);
                        uint32_t capacityPages=uint32_t(std::min(pagesNeeded,pageLimit));
                        uint32_t buried=uint32_t(std::min({deepNeeded,size_t(DeepPageLimit),size_t(gpu.maxBufferLength/DeepPageBytes-1)}));
                        auto limits=val(WriterLimits{capacityPages,buried,left*256,begin});
                        auto log=mem(size_t(covered)*9*8);
                        auto pages=mem((size_t(capacityPages)+1)*VersionBytes);
                        auto deep=mem(size_t(buried+1)*DeepPageBytes);
                        auto counters=mem(size_t(capacityPages+WriterRing)*sizeof(uint32_t));
                        auto jobs=mem(n*4), affected=mem(n*4),seen=mem(n*4);
                        auto history=@[log,pages,deep,counters,limits,jobs];
                        auto retry=mem(n*4);
                        auto state=static_cast<uint32_t *>(counters.contents);
                        std::fill_n(state,WriterRing,0u);
                        state[WriterLive]=state[WriterPriorLive]=state[WriterHighWater]=reserved;
                        // Start with at least several hundred jobs per diagonal
                        // strip. For tiny domains keep the single starting wave.
                        uint32_t strips=std::clamp(band/200u,32u,96u);
                        uint32_t phase=0;
                        if(wetWriters) {
                            auto span=val(std::array<uint32_t,3>{UINT32_MAX,0,0});
                            auto scan=[queue commandBuffer];
                            dispatch(scan,pipe(@"canopy_span"),@[chunks,domain,features,val(begin),span],band);
                            stamp("canopy-span",scan);
                            const auto *range=static_cast<const uint32_t *>(span.contents);
                            if(range[2]>=32) {
                                constexpr uint32_t guard=10;
                                uint32_t length=range[1]-range[0]+2*guard+1;
                                strips=std::max(strips,std::min(length,96u));
                                phase=(range[0]+strips-guard)%strips;
                                std::cout<<"wet span "<<range[0]<<" to "<<range[1]<<" jobs "<<range[2]<<" strips "<<strips<<" phase "<<phase<<std::endl;
                            }
                        }
                        auto first=[queue commandBuffer];
                        auto reset=[first blitCommandEncoder];
                        [reset fillBuffer:log range:NSMakeRange(0,log.length) value:0];
                        [reset fillBuffer:retry range:NSMakeRange(0,retry.length) value:0];
                        [reset fillBuffer:seen range:NSMakeRange(0,seen.length) value:0];
                        [reset endEncoding];
                        auto schedule=[&](id<MTLCommandBuffer> cmd,uint32_t strip){
                            auto batch=val(std::array<uint32_t,4>{(strip+phase)%strips,strips,begin,end});
                            dispatch(cmd,pipe(@"initial_writers"),@[chunks,domain,writers,counters,jobs,batch],band);
                        };
                        schedule(first,0);
                        stamp("writer-bootstrap",first);
                        for(uint32_t pass=0;pass<strips+waves;pass++) {
                            @autoreleasepool {
                                auto next=[queue commandBuffer];
                                uint32_t count=state[WriterJobs];
                                auto epoch=val(pass+1);
                                state[WriterJobs]=state[WriterAffected]=0;
                                if(count) dispatch(next,pipe(@"prepare_writers"),@[adjacent,log,jobs,retry,seen,affected,counters,epoch,limits],count*256);
                                // Divergent writer programs are longest on the sparse
                                // tail. Distribute fewer writers to each SIMD group.
                                uint32_t stride=1;
                                while(count*stride<16384 && stride<32) stride*=2;
                                if(count) runWriters(next,-1-int(stride),count*stride,history);
                                if(count) dispatch(next,pipe(@"validate_writers"),@[adjacent,log,pages,deep,cols,retry,counters,affected,limits],std::min(n,count*9)*256);
                                if(pass+1<strips) schedule(next,pass+1);
                                else dispatch(next,pipe(@"ready_writers"),@[adjacent,retry,counters,jobs],n);
                                stamp("writer-round",next);
                                if(diagnostics || state[WriterErrors]) std::cout<<"writer round "<<pass+1<<" columns "<<state[WriterLive]-reserved<<" buried "<<state[WriterDeep]<<" error "<<state[WriterErrors]<<" retry "<<state[WriterJobs]<<" checked "<<state[WriterAffected]<<" gpu "<<(next.GPUEndTime-next.GPUStartTime)*1000<<std::endl;
                                if(state[WriterErrors]) return (state[WriterErrors]&1u)?BandResult::OutOfDomain:BandResult::Capacity;
                                recycleWriterPages(state,capacityPages);
                                if(pass+1<strips || state[WriterJobs]) continue;
                                auto apply=[queue commandBuffer];
                                dispatch(apply,pipe(@"publish_writers"),@[log,pages,deep,cols,occupancy,veins,overflow,capacity,limits],covered);
                                stamp("writer-publish",apply);
                                waterPages();
                                checkEdits();
                                std::cout<<"writer pages "<<state[WriterHighWater]<<" reserved "<<capacityPages<<" underground "<<state[WriterDeep]<<" of "<<buried<<std::endl;
                                return BandResult::Published;
                            }
                        }
                        return BandResult::OutOfDomain;
                    }
                };
                uint32_t published=0;
                if(parallel) {
                    // Size the log, version pages, free ring and deep edits
                    // together. Larger bands avoid re-starting a short tail of
                    // serial dependencies at every artificial boundary.
                    constexpr size_t columnLog=256*9*8;
                    constexpr size_t perTile=columnLog+pageBudget*(VersionBytes+4)+deepBudget*DeepPageBytes;
                    size_t fixed=(size_t(size[2])+1)*2*columnLog+size_t(n)*16;
                    size_t used=gpu.currentAllocatedSize+fixed;
                    // Driver scratch for the canopy pipeline is outside the
                    // application buffers reported by currentAllocatedSize.
                    size_t budget=gpu.recommendedMaxWorkingSetSize*13/16;
                    size_t available=budget>used?budget-used:0;
                    // Split only if the resident set or an individual buffer
                    // would overflow. Re-starting a dependency chain at a
                    // fixed tile count adds full rounds on large devices.
                    size_t versionLimit=(gpu.maxBufferLength/VersionBytes-1)/pageBudget;
                    size_t logLimit=gpu.maxBufferLength/columnLog;
                    size_t halo=2*(size_t(size[2])+1);
                    size_t deepLimit=std::min<size_t>(DeepPageLimit,gpu.maxBufferLength/DeepPageBytes-1)/deepBudget;
                    size_t bandLimit=std::min({versionLimit,deepLimit,logLimit>halo?logLimit-halo:0});
                    uint32_t maxBand=uint32_t(std::min(std::max<size_t>(available/perTile,8192),std::max<size_t>(bandLimit,1)));
                    std::cout<<"writer band limit "<<maxBand<<" allocated "<<gpu.currentAllocatedSize<<" recommended "<<budget<<std::endl;
                    uint32_t bands=(n+maxBand-1)/maxBand;
                    // An exhausted band owns only speculative pages. Retry a
                    // shorter prefix with the same memory allowance. Advancing
                    // published only after the GPU has committed the prefix keeps
                    // each subsequent writer on the same Z,X predecessor order.
                    uint32_t reserve=(n+bands-1)/bands;
                    uint32_t next=1,width=reserve;
                    while(published<n) {
                        uint32_t boundary=uint32_t(size_t(n)*next/bands);
                        uint32_t end=std::min(boundary,published+width);
                        BandResult state=writeBand(published,end,reserve);
                        if(state==BandResult::Published) {
                            published=end;
                            if(end==boundary) { ++next;width=reserve; }
                            continue;
                        }
                        if(state!=BandResult::Capacity || end-published==1) break;
                        width=(end-published+1)/2;
                        std::cout<<"retry writer prefix "<<published<<" length "<<width<<" reserve "<<reserve<<std::endl;
                    }
                }
                if(published<n) {
                    if(parallel) std::cout<<"Retrying remaining decoration in wave order"<<std::endl;
                    // Never reapply a published prefix on history overflow.
                    if(published) std::memset(writers.contents,0,published);
                    auto dummy=mem(32);
                    auto noHistory=@[dummy,dummy,dummy,dummy,dummy,dummy];
                    for(int first=0;first<waves;first+=16) {
                        @autoreleasepool {
                            auto pass=[queue commandBuffer];
                            for(int wave=first;wave<std::min(waves,first+16);wave++) runWriters(pass,wave,uint32_t(size[3]),noHistory);
                            stamp("decorate",pass);
                        }
                    }
                }
                spread=nil;
                auto neighbors=[queue commandBuffer];
                dispatch(neighbors,pipe(@"plant_neighbors"),@[cols,veins,overflow,capacity],columns);
                stamp("neighbors",neighbors);
                checkEdits();
                std::cout<<"water planes "<<waterPages()<<" reserved "<<reserveSlots<<std::endl;
                write(@"stats.bin",stats);
                write(@"unhandled.bin",unhandled);
                if(diagnostics) {
                    // Keep the diagnostic file independent of the inline
                    // foliage span and of the maximum single buffer length.
                    std::ofstream file([root stringByAppendingPathComponent:@"columns.bin"].fileSystemRepresentation,std::ios::binary);
                    uint32_t width=std::min(columns,1u<<18);
                    auto rows=mem(size_t(width)*DumpBytes);
                    for(uint32_t first=0;first<columns;first+=width) {
                        @autoreleasepool {
                            uint32_t length=std::min(width,columns-first);
                            auto copy=[queue commandBuffer];
                            dispatch(copy,pipe(@"export_columns"),@[cols,veins,overflow,capacity,val(first),rows],length);
                            checked(copy);
                            file.write(static_cast<const char *>(rows.contents),size_t(length)*DumpBytes);
                            if(!file) throw std::runtime_error("Column diagnostic write failed");
                        }
                    }
                    file.close();
                    if(!file || *static_cast<const uint32_t *>(overflow.contents)) throw std::runtime_error("Column diagnostic export failed");
                    stamp("dump");
                }
                auto cam = data(view, @"camera.bin"), atlas = data(assets, @"fluid-sprites.bin"), depth = data(view, @"native-depth.bin");
                auto projection=data(root,@"projection.bin");
                if (projection.length!=176) throw std::runtime_error("Invalid projection input");
                auto layout=static_cast<const uint32_t *>(projection.contents)+40;
                if (!layout[0] || !layout[1] || layout[2]!=17 || depth.length!=size_t(layout[0])*layout[1]*layout[2]*4)
                    throw std::runtime_error("Expected all 17 native depth planes");
                auto models = data(assets, @"models.bin"), ranges = data(assets, @"ranges.bin"), sides = data(assets, @"region-sides.bin");
                if (atlas.length!=48 || cam.length!=96 || info.length!=states*16 || sides.length!=states*states*6 || ranges.length!=(4*states+1)*4)
                    throw std::runtime_error("Expected the near-band camera and 26.3 resources");
                if(rays) {
                    auto rayFlags=data(root,@"ray-domain.bin");
                    if(rayFlags.length!=far.length) throw std::runtime_error("Invalid ray domain");
                    renderFarRays(queue,root,assets,@(argv[9]),projection,domain,tiles,chunks,cols,occupancy,veins,overflow,capacity,rayFlags,info,models,ranges,sides,atlas,quarts,zoom,rules,stamps,perm,pipe,mem,val,data,write,stamp);
                    if(*static_cast<const uint32_t *>(overflow.contents)) throw std::runtime_error("Ray query exceeded the sparse index");
                    stamp("ray-report");
                    if(rayOnly) { saveTimes(); return 0; }
                }
                auto pages=mem(size_t(n+1)*8),lightTiles=mem(size_t(n)*4),meshTiles=mem(size_t(n)*4);
                id<MTLBuffer> offsets=nil,lightIndex=nil;
                uint32_t meshColumns=0;
                auto active=mem(n*4);
                // One word per lighting tile, a separate 4x4x4 mask for mesh
                // work. Wider light propagation never sees a clipped column.
                auto meshMask=(layout[3]&4u)?mem(size_t(n)*16*16):active;
                id<MTLBuffer> faceDepth=depth;
                if(layout[3]) {
                    uint32_t pixels=layout[0]*layout[1];
                    auto occluders=mem(size_t(pixels)*4*((layout[3]&4u)?layout[2]:1));
                    auto visible=[queue commandBuffer];
                    dispatch(visible,pipe(@"region_pixel_depth"),@[projection,depth,occluders],pixels);
                    if(layout[3]&2u) dispatch(visible,pipe(@"region_opaque_depth"),@[projection,chunks,far,cols,info,occluders],n*16);
                    if(layout[3]&4u) {
                        // Keep exactly the same per-phase bound through rejection
                        // and its independent OpenGL coverage check. Only
                        // the final draw starts from the unmodified live depth.
                        faceDepth=occluders;
                        auto clear=[visible blitCommandEncoder];
                        [clear fillBuffer:active range:NSMakeRange(0,active.length) value:0];
                        [clear endEncoding];
                        auto groups=pipe(@"region_column_sections");
                        if(groups.threadExecutionWidth!=32) throw std::runtime_error("Expected 32-lane Metal SIMD groups");
                        dispatch(visible,groups,@[projection,chunks,far,occluders,active,cols,meshMask],n*16*32);
                    } else {
                        auto sections=pipe(@"region_sections");
                        if(sections.threadExecutionWidth!=32) throw std::runtime_error("Expected 32-lane Metal SIMD groups");
                        dispatch(visible,sections,@[projection,chunks,far,occluders,active],n*32);
                    }
                    stamp("sections",visible);
                    write(@"active.bin",active);
                }
                auto activeSky=mem(size_t(n)*4),scratch=mem(128);
                id<MTLBuffer> sky=nil;
                auto solveLight=[&]() {
                    auto minimum=mem(size_t(n)*4);
                    auto lists=[queue commandBuffer];
                    dispatch(lists,pipe(@"light_domain"),@[chunks,domain,tiles,active,minimum,val(layout[3]),pages],n);
                    scan(scan,lists,pages,n);
                    dispatch(lists,pipe(@"light_tiles"),@[pages,lightTiles,meshTiles],n);
                    stamp("light-tiles",lists);
                    auto totals=static_cast<const uint32_t *>(pages.contents)+2*n;
                    if(!totals[1] || totals[1]>totals[0] || totals[0]>n) throw std::runtime_error("Invalid projected light extent");
                    uint32_t lightColumns=totals[0]*256;
                    meshColumns=totals[1]*256;
                    std::cout<<"light tiles "<<totals[0]<<" mesh tiles "<<totals[1]<<" of "<<n<<std::endl;
                    offsets=mem(size_t(lightColumns+1)*8);
                    lightIndex=mem(size_t(lightColumns)*LightIndexBytes);
                    auto sizes=[queue commandBuffer];
                    auto shapes=data(assets,@"light-shapes.bin");
                    if(shapes.length!=256+256*256+states) throw std::runtime_error("Invalid lighting shape table");
                    dispatch(sizes,pipe(@"light_sizes"),@[cols,occupancy,lightIndex,offsets,chunks,domain,tiles,emitterY,minimum,shapes,emission,veins,overflow,capacity,stamps,lightTiles],lightColumns);
                    scan(scan,sizes,offsets,lightColumns);
                    stamp("light-storage",sizes);
                    auto tail=static_cast<const uint32_t *>(offsets.contents)+2*lightColumns;
                    size_t slots=size_t(tail[0])*8+tail[1];
                    std::cout<<"light slots "<<slots<<std::endl;
                    if(slots>INT32_MAX) throw std::runtime_error("Light storage exceeds signed slot addressing");
                    sky=mem(std::max(slots*2,size_t(2)));
                    auto light=[queue commandBuffer];
                    dispatch(light,pipe(@"vertical_light"),@[cols,occupancy,shapes,emission,lightIndex,offsets,sky,veins,overflow,capacity,stamps,lightTiles],lightColumns);
                    stamp("light-init",light);
                    // vertical_light consumed the last prefix offsets. Reuse
                    // both halves as ping-pong column masks until the mesh scan.
                    auto spread=pipe(@"spread_light");
                    light=[queue commandBuffer];
                    for(uint32_t i=0;i<15;i++) dispatch(light,spread,@[chunks,domain,tiles,lightIndex,occupancy,sky,val(i),shapes,offsets,pages,lightTiles],lightColumns);
                    stamp("light",light);
                    auto saved=[queue commandBuffer];
                    auto sections=pipe(@"sky_sections");
                    dispatch(saved,sections,@[lightIndex,occupancy,sky,activeSky,lightTiles],totals[0]*sections.threadExecutionWidth);
                    stamp("sky-sections",saved);
                };
                solveLight();
                std::unique_ptr<OcclusionCheck> check;
                int precision=4;
                if(layout[3]) {
                    check=std::make_unique<OcclusionCheck>();
                    precision=check->subpixelBits();
                    std::cout<<"raster subpixel bits "<<precision<<std::endl;
                }
                float step=std::ldexp(1.f,-std::min(precision,16));
                std::array<float,2> rasterSteps={step,std::min(step,1.f/256.f)};
                auto grid=val(rasterSteps);
                auto meshPipeline=pipe(@"region_mesh");
                if((layout[3]&4u) && meshPipeline.threadExecutionWidth!=32) throw std::runtime_error("Expected 32-lane mesh groups");
                auto mesh = [&](id<MTLCommandBuffer> pass, id<MTLBuffer> output, id<MTLBuffer> rejected, uint32_t emit) {
                    dispatch(pass,meshPipeline,@[chunks,domain,tiles,cols,quarts,zoom,rules,info,sky,far,projection,faceDepth,models,sides,ranges,offsets,output,rejected,val(emit),grid,lightIndex,occupancy,veins,overflow,capacity,activeSky,meshMask,stamps,perm,pages,meshTiles],meshColumns);
                };
                for (;;) {
                    @autoreleasepool {
                        auto count = [queue commandBuffer];
                        mesh(count,scratch,scratch,0);
                        scan(scan,count,offsets,meshColumns);
                        stamp("count",count);
                        auto totals=static_cast<const uint32_t *>(offsets.contents)+2*meshColumns;
                        uint32_t faces=totals[0], dropped=totals[1];
                        std::cout<<"mesh faces "<<faces<<" rejected "<<dropped<<" retry "<<fallback<<std::endl;
                        if (!faces && !dropped) throw std::runtime_error("Empty fixed-view mesh");
                        if (fallback && dropped) throw std::runtime_error("Unfiltered re-emission failed");
                        auto output = mem(std::max(size_t(faces),size_t(1))*44);
                        auto rejected = dropped ? mem(size_t(dropped)*12) : scratch;
                        auto emit = [queue commandBuffer];
                        mesh(emit,output,rejected,1);
                        if(faces) dispatch(emit,pipe(@"shade_blocks"),@[chunks,domain,tiles,cols,quarts,zoom,rules,info,sky,models,output,lightIndex,occupancy,veins,overflow,capacity,activeSky,stamps,perm,pages],faces);
                        stamp("emit",emit);
                        if(*static_cast<const uint32_t *>(overflow.contents)) throw std::runtime_error("Mesh query exceeded the sparse index");
                        if (dropped) {
                            proposed=dropped;
                            auto entries=size_t(std::min(dropped,OcclusionCheck::batch));
                            auto batch=mem(entries*96);
                            auto checks=mem(layout[2]*4),order=mem(entries*layout[2]*24);
                            auto expandRejected=pipe(@"expand_rejected");
                            auto expandBatch=[&](uint32_t first,uint32_t amount) {
                                @autoreleasepool {
                                    auto cmd=[queue commandBuffer];
                                    std::memset(checks.contents,0,checks.length);
                                    auto range=val(std::array<uint32_t,2>{first,amount});
                                    dispatch(cmd,expandRejected,@[rejected,chunks,models,range,batch,checks,order],amount);
                                    stamp("coverage-expand",cmd);
                                    return OcclusionCheck::Geometry{batch.contents,static_cast<const uint32_t *>(checks.contents),static_cast<const uint32_t *>(order.contents)};
                                }
                            };
                            if (check->anySample(dropped,projection,faceDepth,expandBatch)) {
                                if(rasterSteps[1]<step) {
                                    // Retry with only the guaranteed raster precision.
                                    rasterSteps[1]=step;
                                    grid=val(rasterSteps);
                                    std::cout<<"retry with reported raster precision"<<std::endl;
                                    continue;
                                }
                                // Re-emit from this run's unchanged columns. No accepted
                                // world, correction list or reference mesh is loaded.
                                static_cast<uint32_t *>(projection.contents)[43]=0;
                                solveLight();
                                fallback=1;
                                continue;
                            }
                        }
                        stamp("verify");
                        if (!faces) throw std::runtime_error("No visible faces");
                        meshStream={chunks,projection,output,offsets,models,atlas,pages,meshTiles,meshColumns,faces};
                        liveDepth=depth;
                        if(layout[3]&4u) boundedDepth=faceDepth;
                        break;
                    }
                }
            }
            stamp("release-world");
            auto faces=meshStream.faces;
            if(direct) {
                PackedRegion draws{};
                @autoreleasepool {
                    draws=packRegion(queue,root,meshStream,pipe,mem,val,data,scan,stamp);
                }
                if(!diagnostics) meshStream={};
                std::cout << "REGION_READY" << std::endl;
#ifdef FAR_HORIZON
                renderHorizon(gpu,pendingHorizon,root,std::stoull(argv[5]),draws,liveDepth,boundedDepth,stamp);
#endif
                // The draw is ready here. Export only for independent
                // replay, outside the seed-to-buffer interval.
                write(@"source.tbl",draws.ranges);
                write(@"source.vbo",draws.vertices);
            }
            write(@"coverage.bin",val(std::array<uint32_t,3>{faces,proposed,fallback}));
            if(!direct || diagnostics) {
                auto quads=mem(size_t(faces)*128);
                auto expand=[queue commandBuffer];
                dispatch(expand,pipe(@"expand_columns"),@[meshStream.quads,meshStream.chunks,meshStream.models,meshStream.atlas,quads],faces);
                stamp("expand",expand);
                write(@"quads.bin",quads);
            }
            std::cout << "quads " << faces << " proposed " << proposed << " fallback " << fallback << std::endl;
            stamp("store");
            saveTimes();
            return 0;
        } catch (const std::exception &ex) {
            std::cerr << ex.what() << "\n";
            return 1;
        }
    }
}
