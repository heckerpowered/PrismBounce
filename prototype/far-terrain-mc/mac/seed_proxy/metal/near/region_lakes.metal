// The union of ellipsoids occupies at most eight heights. One byte per
// column describes the entire feature. Boundary tests read one snapshot
// before any part of a candidate is published to later decorations.
struct LavaLake {
    PortalWriter writer;
    device const StateInfo *info;
    threadgroup uchar *interior;
    threadgroup uchar *stone;

    static float fraction(thread DecorationRandom &rng) {
        uint hi=rng.bits(26),lo=rng.bits(27);
        return float(hi)*0x1p-26f+float(lo)*0x1p-53f;
    }
    void shape(thread DecorationRandom &rng) {
        for(int i=0;i<256;i++) interior[i]=0;
        int n=4+int(rng.below(4));
        for(int i=0;i<n;i++) {
            float x=fraction(rng)*6.f+3.f;
            float y=fraction(rng)*4.f+2.f;
            float z=fraction(rng)*6.f+3.f;
            float3 radius=float3(x,y,z)*.5f;
            float px=fraction(rng)*(14.f-x)+1.f;
            float py=fraction(rng)*(4.f-y)+2.f;
            float pz=fraction(rng)*(14.f-z)+1.f;
            float3 center=float3(px,py,pz)+radius;
            int3 lo=max(int3(1),int3(ceil(center-radius)));
            int3 hi=min(int3(14,6,14),int3(floor(center+radius)));
            for(int u=lo.x;u<=hi.x;u++) for(int v=lo.z;v<=hi.z;v++) {
                float2 d=(float2(u,v)-center.xz)/radius.xz;
                float r=1.f-dot(d,d);
                uint column=0;
                for(int k=lo.y;k<=hi.y;k++) {
                    float h=(float(k)-center.y)/radius.y;
                    if(h*h<r) column|=1u<<k;
                }
                interior[u*16+v]|=uchar(column);
            }
        }
    }
    uint boundary(int i) const {
        uint mask=interior[i];
        uint around=(mask<<1)|(mask>>1);
        if(i>=16) around|=interior[i-16];
        if(i<240) around|=interior[i+16];
        if(i&15) around|=interior[i-1];
        if((i&15)!=15) around|=interior[i+1];
        return around&~mask;
    }
    static bool protectedBlock(uchar state) { return state==Bedrock || state==Chest; }
    bool solid(int j,int y,uchar state) const {
        return (info[writer.region.model(j,y,state)].renderFlags&4)!=0;
    }
    void place(int2 p,int y,thread DecorationRandom &rng,uint lane) {
        if(!lane) shape(rng);
        simdgroup_barrier(mem_flags::mem_threadgroup);
        p-=8;
        y-=4;
        bool blocked=false;
        for(int i=int(lane);i<256;i+=LakeLanes) {
            uint mask=boundary(i);
            if(!mask) continue;
            int j=writer.region.index(p+int2(i>>4,i&15));
            if(j<0) { blocked=true;break; }
            for(;mask;mask&=mask-1) {
                int k=int(ctz(mask));
                uchar state=writer.region.block(j,y+k);
                if(k>=4 ? state==Water || state==Lava : state!=Lava && !solid(j,y+k,state)) { blocked=true;break; }
            }
        }
        if(simd_any(blocked)) return;
        // Only the upper rim consumes random bits. Preserve the original
        // X,Z,Y stream, then mutate disjoint columns in parallel.
        if(!lane) for(int i=0;i<256;i++) {
            uint rim=boundary(i);
            uint keep=rim;
            for(uint m=rim&0xf0u;m;m&=m-1) if(!rng.below(2)) keep&=~(1u<<ctz(m));
            stone[i]=uchar(keep);
        }
        simdgroup_barrier(mem_flags::mem_device|mem_flags::mem_threadgroup);
        for(int i=int(lane);i<256;i+=LakeLanes) {
            uint rim=stone[i];
            if(!(rim|interior[i])) continue;
            int j=writer.region.index(p+int2(i>>4,i&15));
            if(j<0) continue;
            for(uint mask=interior[i];mask;mask&=mask-1) {
                int k=int(ctz(mask));
                uchar state=writer.region.block(j,y+k);
                uchar result=k<4?Lava:Air;
                if(state!=result && !protectedBlock(state)) writer.set(j,y+k,result);
            }
            for(;rim;rim&=rim-1) {
                int k=int(ctz(rim));
                uchar state=writer.region.block(j,y+k);
                if(!protectedBlock(state) && !log_state(state) && !leaf_state(state) && solid(j,y+k,state)) writer.set(j,y+k,Stone);
            }
            if(interior[i] && writer.region.read(j).oceanFloor<=y+6) {
                int top=y+6;
                while(top>=-64 && !trait(writer.region.block(j,top),15)) top--;
                writer.region.edit(j).oceanFloor=top;
            }
        }
    }
    void attempt(ulong seed,int2 chunk,int feature,device const BiomeRule *rules,uint lane) {
        auto rng=grove_stream(seed,chunk,1,feature);
        if(uniform01(rng)>=1.f/(feature?200.f:9.f)) return;
        int x=int(rng.below(16)),z=int(rng.below(16));
        int2 p=chunk*16+int2(x,z);
        int j=writer.region.index(p);
        device const RegionColumn &surface=writer.region.world.cols[j];
        int y=surface.y+1;
        if(!feature) {
            y=int(rng.below(320));
            if(y-32>surface.terrainFloor-4) return;
            if(!lane) {
                int bottom=y-32;
                while(y>bottom && !writer.region.block(j,y)) y--;
                if(y>surface.terrainFloor-4 || !writer.region.block(j,y)) y=-64;
            }
            y=simd_broadcast_first(y);
        }
        if(y<=-60 || !(rules[writer.region.biome(p,y)].environment&(16u<<feature))) return;
        place(p,y,rng,lane);
    }
};

kernel void place_lakes(constant ulong &seed,constant ulong &zoom,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,device const BiomeRule *rules,device const StateInfo *info,device const uint *stamps,device Occupancy *cells,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device atomic_int *emitterY,device const uchar *writers,constant int &wave,device const int2 *chunks,device ColumnAccess *log,device ColumnVersion *pages,device DeepEdits *deep,device atomic_uint *counters,constant WriterLimits &limits,device const uint *jobs,uint row [[threadgroup_position_in_grid]],uint lane [[thread_index_in_simdgroup]]) {
    int tile=wave< -1?int(jobs[row]):int(row);
    if(wave>=0) {
        int x=wave-3*int(row);
        if(x<0 || x>=domain.z) return;
        tile=tiles[row*domain.z+x];
    }
    if(tile<0 || !writers[tile]) return;
    Region r{domain,tiles,cols,quarts,zoom,{cells,{sites,overflow,capacity}},stamps};
    FeatureRegion view{r,{log,pages,deep,counters,chunks,limits,wave<0?tile:-1}};
    view.history.lane=lane;
    threadgroup uchar inner[256],stone[256];
    LavaLake lake{{view,cells,emitterY,false,false},info,inner,stone};
    lake.attempt(seed,chunks[tile],0,rules,lane);
    simdgroup_barrier(mem_flags::mem_device|mem_flags::mem_threadgroup);
    lake.attempt(seed,chunks[tile],1,rules,lane);
}
