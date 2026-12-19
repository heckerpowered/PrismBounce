// A dungeon's underground opening can admit a root system even when no
// camera ray sees the room. Check the shell before touching its interior.
// One SIMD group follows the two original streams for a single chunk.
struct MonsterRoom {
    PortalWriter writer;
    int2 center,radius;
    int y;

    bool solid(int j,int h) const { return (growth_flags[writer.region.block(j,h)]&1u)!=0; }

    // Walk two opposite pairs of edges once. Even the largest perimeter
    // fits in 32 lanes. Distinct columns have distinct version records.
    bool fits(uint lane) const {
        bool centerOK=false;
        if(!lane) {
            int j=writer.region.index(center);
            centerOK=solid(j,y-1) && solid(j,y+4);
        }
        if(!simd_broadcast_first(int(centerOK))) return false;
        int span=2*(radius.x+radius.y);
        int t=int(lane),k=t%span;
        bool opening=false;
        if(t<2*span) {
            int2 d=k<2*radius.x?int2(k-radius.x,-radius.y):int2(radius.x,k-2*radius.x-radius.y);
            int j=writer.region.index(center+(t<span?d:-d));
            opening=!writer.region.block(j,y) && !writer.region.block(j,y+1);
        }
        uint holes=simd_sum(uint(opening));
        if(!holes || holes>5) return false;
        simdgroup_barrier(mem_flags::mem_device);
        int width=2*radius.x+1;
        bool failed=false;
        for(int q=t;q<width*(2*radius.y+1);q+=32) {
            int2 d=int2(q%width,q/width)-radius;
            if(all(d==0)) continue;
            int j=writer.region.index(center+d);
            if(!solid(j,y-1) || !solid(j,y+4)) { failed=true;break; }
        }
        return !simd_any(failed);
    }

    void replace(int j,int h,uchar old,uchar state) {
        if(old!=Chest && old!=Spawner && old!=Bedrock && old!=state) writer.set(j,h,state);
    }

    // Only successful attempts consume floor, loot and mob draws. Keep
    // the original X, descending Y, Z order across conditional writes.
    __attribute__((noinline)) void carve(thread DecorationRandom &rng) {
        for(int x=-radius.x;x<=radius.x;x++) for(int h=y+3;h>=y-1;h--) for(int z=-radius.y;z<=radius.y;z++) {
            int j=writer.region.index(center+int2(x,z));
            uchar old=writer.region.block(j,h);
            bool boundary=h==y-1 || any(abs(int2(x,z))==radius);
            if(!boundary) replace(j,h,old,Air);
            else if(!solid(j,h-1)) writer.set(j,h,Air);
            else if(old!=Chest && (growth_flags[old]&1u)) {
                bool mossy=h==y-1 && rng.below(4)!=0;
                replace(j,h,old,mossy?MossyCobble:Cobble);
            }
        }
        for(int c=0;c<2;c++) for(int k=0;k<3;k++) {
            int x=int(rng.below(2*radius.x-1));
            int z=int(rng.below(2*radius.y-1));
            int2 p=center+int2(x,z)-radius+1;
            int j=writer.region.index(p);
            if(writer.region.block(j,y)) continue;
            int walls=0;
            for(int f=2;f<6;f++) walls+=int(solid(writer.region.index(p+side_offset[f].xz),y));
            if(walls!=1) continue;
            writer.set(j,y,Chest);
            rng.javaLong();
            break;
        }
        int j=writer.region.index(center);
        replace(j,y,writer.region.block(j,y),Spawner);
        if(writer.region.block(j,y)==Spawner) rng.below(4);
    }

    void place(ulong seed,int2 chunk,uint step,uint lane) {
        auto rng=grove_stream(seed,chunk,3,step);
        for(int i=0;i<(step==2?10:4);i++) {
            int x=int(rng.below(16));
            int z=int(rng.below(16));
            center=chunk*16+int2(x,z);
            y=step==2?int(rng.below(320)):int(rng.below(58))-58;
            radius.x=3+int(rng.below(2));
            radius.y=3+int(rng.below(2));
            if(!fits(lane)) continue;
            simdgroup_barrier(mem_flags::mem_device);
            if(!lane) carve(rng);
            rng.source.a=as_type<ulong>(simd_broadcast_first(as_type<uint2>(rng.source.a)));
            rng.source.b=as_type<ulong>(simd_broadcast_first(as_type<uint2>(rng.source.b)));
            simdgroup_barrier(mem_flags::mem_device);
        }
    }
};

kernel void place_rooms(constant ulong &seed,constant ulong &zoom,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,device const uchar *cold,device const uint *stamps,device Occupancy *cells,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device atomic_int *emitterY,device const uchar *writers,constant int &wave,device const int2 *chunks,device ColumnAccess *log,device ColumnVersion *pages,device DeepEdits *deep,device atomic_uint *counters,constant WriterLimits &limits,device const uint *jobs,uint row [[threadgroup_position_in_grid]],uint lane [[thread_index_in_simdgroup]]) {
    int tile=wave< -1?int(jobs[row]):int(row);
    if(wave>=0) {
        int x=wave-3*int(row);
        if(x<0 || x>=domain.z) return;
        tile=tiles[row*domain.z+x];
    }
    if(tile<0 || !writers[tile]) return;
    Region r{domain,tiles,cols,quarts,zoom,{cells,{sites,overflow,capacity}},stamps};
    FeatureRegion view{r,{log,pages,deep,counters,chunks,limits,wave<0?tile:-1}};
    MonsterRoom room{{view,cells,emitterY,false,false}};
    room.place(seed,chunks[tile],2,lane);
    room.place(seed,chunks[tile],3,lane);
}
