// A template pool touches a small fraction of the domain. Allocate model records
// only there, and keep the ordering of the structure pieces within each tile.
kernel void allocate_stamps(device const uint *claimed,device const uint *tiles,device uint *stamps,device atomic_uint *cursor,uint page [[thread_position_in_grid]]) {
    uint tile=tiles[page],stride=SurfaceStampWords+claimed[tile]-1u;
    uint start=atomic_fetch_add_explicit(cursor,StampHeaderWords+256u*stride,memory_order_relaxed);
    stamps[tile]=start;
    stamps[start]=stride;
    stamps[start+1]=page;
}

inline int4 village_window(int2 chunk,int4 grid,device const int4 *pools) {
    int radius=pools[1].w,spacing=pools[0].x;
    int2 lo=int2(floor_div(chunk.x-radius,spacing),floor_div(chunk.y-radius,spacing))-grid.xy;
    int2 hi=int2(floor_div(chunk.x+radius,spacing),floor_div(chunk.y+radius,spacing))-grid.xy;
    return int4(lo,hi);
}

kernel void village_pages(device const int2 *chunks,constant int4 &grid,device const int4 *pools,device const CityStart *villages,device uint *pages,device uint *claimed,device atomic_uint *count,uint tile [[thread_position_in_grid]]) {
    if(claimed[tile]) return;
    int2 chunk=chunks[tile];
    int4 area=village_window(chunk,grid,pools);
    for(int z=area.y;z<=area.w;z++) for(int x=area.x;x<=area.z;x++) {
        device const CityStart &site=villages[z*grid.z+x];
        if(any(abs(site.info.xy-chunk)>pools[1].w)) continue;
        for(int k=0;k<site.info.z;k++) {
            device const CityPiece &p=site.pieces[k];
            if(any(p.low.xz>chunk*16+15) || any(p.high.xz<chunk*16) || (!pools[p.origin.w+1].z && pools[p.origin.w+1].w<=0)) continue;
            claimed[tile]=1;
            pages[atomic_fetch_add_explicit(count,1u,memory_order_relaxed)]=tile;
            return;
        }
    }
}

// Rule processors see the raw position before the terrain projection. The
// location test follows the input test, including its random consumption.
inline uint village_model(device const int4 *blocks,int at,int rotation,int3 raw,uchar where) {
    int n=blocks[at].x;
    if(n) {
        LegacyStream rng(ulong(location_hash(raw.x,raw.y,raw.z)));
        for(int r=0;r<n;r++) {
            int4 test=blocks[at+2+2*r];
            float chance=as_type<float>(test.y);
            if(chance>=0.f && !(rng.unit()<chance)) continue;
            if(test.x<0 || test.x==where) return uint(blocks[at+3+2*r][rotation]);
        }
    }
    return uint(blocks[at+1][rotation]);
}

// Underground structures run after trail ruins. Air in a single pool
// element is an explicit opening. Resolve competing pieces in layout order
// before publishing the final model at each height to the feature writer.
kernel void trial_cells(device const int2 *chunks,constant int4 &grid,device const int4 *pools,device const TrialStart *trials,device const int4 *blocks,device const uint *pages,device uint *stamps,device RegionColumn *cols,device const Occupancy *cells,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device atomic_int *emitterY,device const uchar *emission,uint i [[thread_position_in_grid]]) {
    uint tile=pages[i>>8],lane=i&255u,j=tile*256+lane;
    uint base=stamp_base(stamps,j);
    int2 chunk=chunks[tile],pos=chunk*16+int2(lane&15,lane>>4);
    Region terrain{int4(0),nullptr,cols,nullptr,0,{cells,{sites,overflow,capacity}}};
    int2 lo=int2(floor_div(chunk.x-10,34),floor_div(chunk.y-10,34))-grid.xy;
    int2 hi=int2(floor_div(chunk.x+10,34),floor_div(chunk.y+10,34))-grid.xy;
    uint count=stamps[base];
    for(int z=lo.y;z<=hi.y;z++) for(int x=lo.x;x<=hi.x;x++) {
        device const TrialStart &site=trials[z*grid.z+x];
        if(any(abs(site.info.xy-chunk)>10)) continue;
        for(int k=0;k<site.info.z;k++) {
            device const CityPiece &p=site.pieces[k];
            if(any(pos<p.low.xz) || any(pos>p.high.xz)) continue;
            int turn=p.high.w;
            int2 uv=city_turn(int3(pos.x-p.origin.x,0,pos.y-p.origin.z),(-turn)&3).xz;
            int4 meta=pools[p.origin.w+1];
            int4 column=blocks[meta.z+uv.y*pools[p.origin.w].x+uv.x];
            for(int b=0;b<column.y;b++) {
                int4 block=blocks[column.x+b];
                int y=p.origin.y+block.x;
                uint slot=count+1;
                for(uint t=count;t>0;t--) {
                    if(int(stamps[base+t]>>22)==y+64) { slot=t; break; }
                }
                if(meta.y) {
                    uint where=slot<=count?(stamps[base+slot]&16383u):uint(terrain.block(j,y));
                    if(structure_support[where]&64u) continue;
                }
                uint value=village_model(blocks,block.y,turn,int3(pos.x,y,pos.y),Air);
                if(slot>=stamp_stride(stamps,tile)) {
                    atomic_store_explicit(overflow,1u,memory_order_relaxed);
                    return;
                }
                stamps[base+slot]=value|(uint(y+64)<<22);
                count=max(count,slot);
                if(emission[value&16383u]) atomic_fetch_max_explicit(emitterY+tile,y,memory_order_relaxed);
            }
        }
    }
    stamps[base]=count;
}

// Archaeology works on the entire transformed piece. Clipping first
// would restart the shuffle and grant a fresh quota in every chunk.
struct GravelSelection {
    ushort count;
    ushort chosen[9];
};

kernel void trail_gravel(constant ulong &world,device const int4 *pools,device const CityStart *villages,device const int4 *blocks,device GravelSelection *selected,uint i [[thread_position_in_grid]]) {
    device const CityStart &site=villages[i/384];
    uint k=i%384;
    if(k>=uint(site.info.z)) return;
    device const CityPiece &p=site.pieces[k];
    int header=pools[p.origin.w+1].z-1;
    int4 spec=blocks[header];
    LegacyStream base(world);
    LegacyStream rng(base.nextLong()^ulong(location_hash(p.origin.x,p.origin.y,p.origin.z)));
    ushort order[1024];
    city_shuffle(order,spec.x,rng);
    ushort count=0;
    for(int j=0;j<spec.x && count<spec.y;j++) {
        int4 cell=blocks[header-spec.x+order[j]];
        if(!cell.w) continue;
        int3 raw=p.origin.xyz+city_turn(cell.xyz,p.high.w);
        if(village_model(blocks,cell.w,p.high.w,raw,Air)==uint(spec.z))
            selected[i].chosen[count++]=order[j];
    }
    selected[i].count=count;
}

kernel void village_cells(device const int2 *chunks,constant int4 &grid,device const int4 *pools,device const CityStart *villages,device const int4 *blocks,device const uint *pages,device uint *stamps,device RegionColumn *cols,device const Occupancy *cells,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device atomic_int *emitterY,device const uchar *emission,device int4 *events,device const GravelSelection *selected,uint i [[thread_position_in_grid]]) {
    uint tile=pages[i>>8],lane=i&255u,j=tile*256+lane;
    uint base=stamp_base(stamps,j);
    int2 chunk=chunks[tile],pos=chunk*16+int2(lane&15,lane>>4);
    Region terrain{int4(0),nullptr,cols,nullptr,0,{cells,{sites,overflow,capacity}}};
    int4 area=village_window(chunk,grid,pools);
    uint count=stamps[base];
    device int4 *actions=events+(i>>8)*32;
    int actionCount=lane?0:actions[0].x;
    for(int z=area.y;z<=area.w;z++) for(int x=area.x;x<=area.z;x++) {
        device const CityStart &site=villages[z*grid.z+x];
        if(any(abs(site.info.xy-chunk)>pools[1].w)) continue;
        for(int k=0;k<site.info.z;k++) {
            device const CityPiece &p=site.pieces[k];
            int4 shape=pools[p.origin.w],meta=pools[p.origin.w+1];
            if(!lane && meta.w && all(p.low.xz<=chunk*16+15) && all(p.high.xz>=chunk*16)) {
                int step=pools[2+site.info.w].w;
                int n=meta.w>0?1:pools[-meta.w].x;
                for(int m=0;m<n;m++) {
                    int3 at=p.origin.xyz;
                    if(meta.w<0) at+=city_turn(pools[-meta.w+1+m].xyz,p.high.w);
                    if(any((at.xz>>4)!=chunk)) continue;
                    if(++actionCount>=32) {
                        atomic_store_explicit(overflow,1u,memory_order_relaxed);
                        return;
                    }
                    actions[actionCount]=int4(at,(step<<8)|max(meta.w,0));
                }
            }
            if(any(pos<p.low.xz) || any(pos>p.high.xz)) continue;
            if(!meta.z) continue;
            int turn=p.high.w;
            int2 uv=city_turn(int3(pos.x-p.origin.x,0,pos.y-p.origin.z),(-turn)&3).xz;
            int4 column=blocks[meta.z+uv.y*shape.x+uv.x];
            for(int b=0;b<column.y;b++) {
                int4 block=blocks[column.x+b];
                int raw=p.origin.y+block.x;
                int y=meta.x?raw:cols[j].y+block.x;
                if(y< -64 || y>319) continue;
                uchar where=terrain.block(j,raw);
                for(int t=int(count);t>0;t--) {
                    uint prior=stamps[base+t];
                    if(int(prior>>22)-64==raw) { where=uchar(prior>>14);break; }
                }
                uint value=village_model(blocks,block.y,turn,int3(pos.x,raw,pos.y),where);
                if(pools[2+site.info.w].z<0) {
                    device const GravelSelection &gravel=selected[(z*grid.z+x)*384+k];
                    for(int m=0;m<gravel.count;m++) if(gravel.chosen[m]==block.z) value=uint(blocks[meta.z-1].w);
                } else if(!value) {
                    // Only legacy single pool elements discard air.
                    continue;
                }
                if(count+1>=stamp_stride(stamps,tile)) {
                    atomic_store_explicit(overflow,1u,memory_order_relaxed);
                    return;
                }
                stamps[base+(++count)]=value|(uint(y+64)<<22);
                if(emission[value&16383u]) atomic_fetch_max_explicit(emitterY+tile,y,memory_order_relaxed);
            }
        }
    }
    if(!lane) actions[0].x=actionCount;
    stamps[base]=count;
}

// FeaturePoolElement shares the structure placement stream with all preceding
// pieces of the same type in this chunk, including container loot rolls.
enum VillageFeature { Container, OakTree, SpruceTree, PineTree, AcaciaTree, PlainsFlowers, TaigaGrass, BerryPatch, HayPile, SnowPile, IcePile, PumpkinPile, MelonPile, CactusPatch,
                      BirchTree, FancyOakTree, BirchBees, FancyOakBees, TallBirchBees, CherryTree, CherryBees,
                      MegaPine, MegaSpruce, SnowSpruce, PaleOakTree, RedPoplarTree, OrangePoplarTree, YellowPoplarTree,
                      JungleTree, MegaJungleTree, CampBamboo };
void camp_jungle(thread Decoration &writer,int3 p,int kind,thread DecorationRandom &rng);

// patch_cactus is shared by village pieces, deserts and badlands.
// Sample both layer heights before truncating from the flower end.
inline void cactus_patch(thread Decoration &writer,int3 origin,thread DecorationRandom &rng) {
    FeatureRegion region=writer.region;
    for(int n=0;n<10;n++) {
        int dx=writer.offset(rng,7),dy=writer.offset(rng,3),dz=writer.offset(rng,7);
        int3 p=origin+int3(dx,dy,dz);
        int j=region.index(p.xz);
        if(j<0 || region.block(j,p.y)) continue;
        uchar below=region.block(j,p.y-1),above=region.block(j,p.y+1);
        if((below!=Cactus && below!=Sand && below!=RedSand) || above==Water || above==Lava) continue;
        bool blocked=false;
        for(int d=0;d<4;d++) {
            int2 offset=d<2?int2(1-2*d,0):int2(0,5-2*d);
            uchar neighbor=region.block(region.index(p.xz+offset),p.y);
            if((growth_flags[neighbor]&1u) || neighbor==Lava) { blocked=true;break; }
        }
        if(blocked) continue;
        int body=1+int(rng.below(1+rng.below(3)));
        int height=body+int(rng.below(4)==3);
        for(int h=0;h<height && !region.block(j,p.y+h+1);h++) writer.put(j,p.y+h,h<body?Cactus:CactusFlower);
    }
}

inline void village_patch(thread Decoration &writer,int3 p,int kind,thread DecorationRandom &rng) {
    bool flowers=kind==PlainsFlowers;
    int count=flowers?64:kind==TaigaGrass?32:96;
    for(int i=0;i<count;i++) {
        int dx=writer.offset(rng,flowers?6:7);
        int dy=writer.offset(rng,flowers?2:3);
        int dz=writer.offset(rng,flowers?6:7);
        int3 q=p+int3(dx,dy,dz);
        int j=writer.region.index(q.xz);
        if(j<0 || writer.region.block(j,q.y)) continue;
        uchar below=writer.region.block(j,q.y-1);
        if(kind==BerryPatch && below!=Grass) continue;
        uchar state=flowers?writer.flowers.plains(q,rng):kind==TaigaGrass?(rng.below(5)?Fern:ShortGrass):BerryBush;
        if(sapling(below)) writer.put(j,q.y,state);
    }
}

// BlockPos.betweenClosed increments X, then Y, then Z. A failed
// placement consumes neither the rotated nor the weighted provider.
inline void village_pile(thread Decoration &writer,int3 origin,int kind,thread DecorationRandom &rng,device atomic_int *emitterY) {
    if(origin.y< -59) return;
    int rx=2+int(rng.below(2)),rz=2+int(rng.below(2));
    for(int z=-rz;z<=rz;z++) for(int y=0;y<=1;y++) for(int x=-rx;x<=rx;x++) {
        float limit=uniform01(rng)*10.f;
        limit-=uniform01(rng)*6.f;
        if(float(x*x+z*z)>limit && uniform01(rng)>=.031f) continue;
        int j=writer.region.index(origin.xz+int2(x,z));
        int h=origin.y+y;
        if(j<0 || writer.region.block(j,h)) continue;
        uchar below=writer.region.block(j,h-1);
        uint support=writer.region.model(j,h-1,below);
        if(support==pile_models[4]?!rng.bits(1):!sturdy_top[support]) continue;
        uchar state=Pumpkin;
        uint variant=255;
        if(kind==HayPile) {
            // RotatedBlockProvider draws a direction (D,U,N,S,W,E)
            // and only then uses its axis. The model table is X,Y,Z.
            const uint axis[6]={1,1,2,2,0,0};
            variant=240+axis[rng.below(6)];
        }
        else if(kind==IcePile) state=rng.below(6)?PackedIce:BlueIce;
        else if(kind==SnowPile) state=Snow;
        else if(kind==MelonPile) state=Melon;
        else if(rng.below(20)==19) variant=243;
        if(!writer.put(j,h,state) || variant==255) continue;
        writer.region.setVariant(j,h,state,variant);
        if(variant==243) atomic_fetch_max_explicit(emitterY+j/256,h,memory_order_relaxed);
    }
}

inline void village_features(thread Decoration &writer,device const int4 *actions,ulong world,int2 chunk,device atomic_int *emitterY) {
    int step=-1;
    DecorationRandom rng(0);
    for(int k=1;k<=actions[0].x;k++) {
        int4 action=actions[k];
        int kind=action.w&255;
        if(step!=(action.w>>8)) {
            step=action.w>>8;
            rng=grove_stream(world,chunk,0,step);
        }
        if(kind>=HayPile && kind<=MelonPile) { village_pile(writer,action.xyz,kind,rng,emitterY);continue; }
        if(kind==CactusPatch) { cactus_patch(writer,action.xyz,rng);continue; }
        if(kind==Container) { rng.javaLong();continue; }
        if(kind>=PlainsFlowers && kind<=BerryPatch) { village_patch(writer,action.xyz,kind,rng);continue; }
        int2 p=action.xz;
        int j=writer.region.index(p);
        int y=action.y;
        if(kind==SnowSpruce) {
            for(int h=0;h<8 && writer.region.block(j,y)==Powder;h++) y++;
            uchar below=writer.region.block(j,y-1);
            if(writer.region.block(j,y)==Powder || (below!=SnowBlock && below!=Powder)) continue;
        } else if(kind!=CampBamboo && !sapling(writer.region.block(j,y-1))) continue;
        if(kind>=JungleTree) {
            camp_jungle(writer,action.xyz,kind,rng);
            continue;
        }
        // Checked placements test survival, then draw the dimensions
        // before TreeFeature tests clearance. A blocked origin still
        // advances the shared stream for the next piece.
        if(kind==AcaciaTree) writer.acacia(p,y,rng);
        else if(kind==SpruceTree || kind==PineTree || kind==SnowSpruce) writer.spruce(p,y,rng,kind==PineTree);
        else if(kind==MegaPine || kind==MegaSpruce) writer.giantConifer(p,y,kind==MegaSpruce,rng);
        else if(kind==CherryTree || kind==CherryBees) writer.cherry(p,y,rng,kind==CherryBees);
        else if(kind==PaleOakTree) writer.darkOak<true>(p,y,rng);
        else if(kind>=RedPoplarTree) poplar_tree(writer,p,y,kind==RedPoplarTree?RedPoplar:kind==OrangePoplarTree?OrangePoplar:YellowPoplar,false,rng);
        else {
            bool birch=kind==BirchTree || kind==BirchBees || kind==TallBirchBees;
            float chance=kind==TallBirchBees?.002f:kind==BirchBees || kind==FancyOakBees?.02f:0.f;
            writer.broadleaf(p,y,birch?BirchLog:OakLog,kind==TallBirchBees,kind==FancyOakTree || kind==FancyOakBees,chance,false,rng);
        }
        writer.finishTree();
    }
}

// Publish only the part belonging to this writer. Neighboring features can
// observe these states only after the same writer as in a Z,X pass.
kernel void place_buildings(constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uint *stamps,device Occupancy *cells,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device atomic_int *emitterY,device const uchar *writers,constant int &wave,device const int2 *chunks,constant ulong &world,device const BiomeRule *rules,device const PerlinOctave *flowerOct,device const StackLayer *flowerLayers,device const int4 *events,device ColumnAccess *log,device ColumnVersion *pages,device DeepEdits *deep,device atomic_uint *counters,constant WriterLimits &limits,device const uint *jobs,uint row [[threadgroup_position_in_grid]],uint lane [[thread_index_in_simdgroup]]) {
    int tile=wave< -1?int(jobs[row]):int(row);
    if(wave>=0) {
        int x=wave-3*int(row);
        if(x<0 || x>=domain.z) return;
        tile=tiles[row*domain.z+x];
    }
    if(tile<0 || !writers[tile] || !stamps[tile]) return;
    Region r{domain,tiles,cols,nullptr,0,{cells,{sites,overflow,capacity}},stamps};
    FeatureRegion view{r,{log,pages,deep,counters,chunks,limits,wave<0?tile:-1}};
    view.history.lane=lane;
    PortalWriter writer{view,cells,emitterY,false,false};
    // Each lane owns disjoint columns. A village tree may read any of
    // them, so replay its feature stream only after the template writes.
    for(int j=tile*256+lane;j<(tile+1)*256;j+=LakeLanes) {
        uint base=stamp_base(stamps,j);
        uint entries=stamps[base];
        if(!entries) continue;
        int floorY=view.read(j).oceanFloor;
        for(uint k=1;k<=entries;k++) {
            uint entry=stamps[base+k];
            if((entry>>22)>=384) continue; // portals and relative templates run in their own steps
            int y=int(entry>>22)-64;
            uchar state=uchar(entry>>14);
            writer.set(j,y,state);
            if(trait(state,15)) floorY=max(floorY,y);
        }
        view.edit(j).oceanFloor=floorY;
    }
    simdgroup_barrier(mem_flags::mem_device);
    if(lane) return;
    uint page=stamps[stamps[tile]+1];
    if(events[page*32].x) {
        Decoration plants{view,rules,chunks[tile]*16,uint4(0),{flowerOct,flowerLayers}};
        village_features(plants,events+page*32,world,chunks[tile],emitterY);
    }
}

// After the last placement each page only needs room for its busiest
// column. Retain the format and the original index into the event list.
kernel void stamp_sizes(device const uint *pages,device const uint *input,device uint2 *sizes,uint page [[threadgroup_position_in_grid]],uint lane [[thread_index_in_simdgroup]]) {
    uint first=pages[page]*256;
    uint length=0;
    for(uint k=lane;k<256;k+=32) length=max(length,input[stamp_base(input,first+k)]);
    uint stride=simd_max(length)+1;
    if(!lane) sizes[page]=uint2(StampHeaderWords+stride*256,0);
}

// Join against the placed neighbors, not the original template. All five
// shapes share facing and half. Read from immutable stamps so neighboring
// work items can choose their own shape independently.
inline int stair_at(thread const Region &r,device const ushort *stairs,int2 pos,int level) {
    int j=r.index(pos);
    if(j<0) return -1;
    uint first=stamp_base(r.stamps,j);
    for(int k=first?int(r.stamps[first]):0;k>0;k--) {
        uint entry=r.stamps[first+k];
        if(int((entry>>22)&511)==level) return int(stairs[6*(entry&16383u)])-1;
    }
    return -1;
}
inline int stair_join(thread const Region &r,device const ushort *stairs,int2 pos,int level,int orientation) {
    int facing=orientation&3;
    for(int k=0;k<2;k++) {
        int2 near=pos+city_steps[(facing+3+2*k)&3].xz;
        int other=stair_at(r,stairs,near,level);
        if(other<0 || ((other^orientation)&5)!=1) continue;
        int2 side=city_steps[(other+1+2*k)&3].xz;
        if(stair_at(r,stairs,pos+side,level)==orientation) continue;
        return (k?1:3)+int((other&3)!=((facing+3)&3));
    }
    return 0;
}

kernel void join_stairs(device const int2 *chunks,constant int4 &domain,device const int *tiles,device const uint *pages,device const ushort *stairs,device const uint *input,device uint *output,device const uint2 *offsets,constant uint &tilesCount,uint i [[thread_position_in_grid]]) {
    uint page=i>>8, tile=pages[page], lane=i&255u;
    uint base=stamp_base(input,tile*256+lane);
    uint start=tilesCount+offsets[page].x;
    uint stride=(offsets[page+1].x-offsets[page].x-StampHeaderWords)/256;
    if(!lane) {
        output[tile]=start;
        output[start]=stride;
        output[start+1]=input[input[tile]+1];
    }
    uint dest=start+StampHeaderWords+lane*stride;
    output[dest]=input[base];
    for(uint k=1;k<=input[base];k++) {
        uint entry=input[base+k];
        uint model=entry&16383u;
        int code=int(stairs[6*model])-1;
        if(code<0) {
            output[dest+k]=entry;
            continue;
        }
        Region r{domain,tiles,nullptr,nullptr,0,{},input};
        int2 pos=chunks[tile]*16+int2(lane&15,lane>>4);
        int shape=stair_join(r,stairs,pos,int((entry>>22)&511),code);
        output[dest+k]=(entry&~16383u)|uint(stairs[6*model+1+shape]);
    }
}
