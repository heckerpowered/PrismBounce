// Worldgen step 2, index 2. A buried cavity can originate roots that
// surface in a later tree pass. Keep the original X, Y, Z iteration
// order for the conditional draws. A group sees 32 distinct columns at
// a time, so no two lanes edit the same copy-on-write page concurrently.
inline int3 geode_point(int3 origin,uint k) {
    return origin+int3(k%33,k/33%33,k/1089)-16;
}
inline bool geode_replaceable(uchar state) {
    return state!=Bedrock && state!=Spawner && state!=Chest;
}
inline float geode_density(int3 delta,int bias) {
    return 1.f/sqrt(float(delta.x*delta.x+delta.y*delta.y+delta.z*delta.z+bias));
}
// Noise, layer thresholds and crack geometry depend only on the feature
// stream. They can be solved in parallel before any ordered writer runs.
// The validity check and all material reads stay at the writer's turn.
struct GeodeShape {
    int4 center,points[4],crack;
    float4 limits;
    ulong2 random;
};
static_assert(sizeof(GeodeShape)==128,"geode shape stride");

kernel void geode_sites(constant ulong &seed,device const int2 *chunks,device const uchar *writers,device uint *indices,device GeodeShape *shapes,device atomic_uint *total,uint tile [[thread_position_in_grid]]) {
    indices[tile]=0;
    if(!writers[tile]) return;
    auto rng=grove_stream(seed,chunks[tile],2,2);
    if(uniform01(rng)>=1.f/24.f) return;
    int2 base=chunks[tile]*16;
    int x=base.x+int(rng.below(16)),z=base.y+int(rng.below(16));
    int3 origin=int3(x,int(rng.below(89))-58,z);
    int count=3+int(rng.below(2));
    float adjustment=float(count)/6.f;
    float inner=1.f/sqrt(2.2f+adjustment);
    float middle=1.f/sqrt(3.2f+adjustment);
    float outer=1.f/sqrt(4.2f+adjustment);
    float threshold=1.f/sqrt(2.f+LavaLake::fraction(rng)*.5f+(count>3?adjustment:0.f));
    bool cracked=uniform01(rng)<.95f;
    uint index=atomic_fetch_add_explicit(total,1u,memory_order_relaxed);
    indices[tile]=index+1;
    device GeodeShape &shape=shapes[index];
    for(int k=0;k<count;k++) {
        int dx=4+int(rng.below(3)),dy=4+int(rng.below(3)),dz=4+int(rng.below(3));
        int3 p=origin+int3(dx,dy,dz);
        shape.points[k]=int4(p,1+int(rng.below(2)));
    }
    int side=cracked?int(rng.below(4)):3;
    int offset=count*2+1;
    int3 crack=origin+int3(side==0 || side==2?offset:0,0,side==1 || side==2?offset:0);
    shape.center=int4(origin,count);
    shape.crack=int4(crack,int(cracked));
    shape.limits=float4(outer,middle,inner,threshold);
    shape.random=ulong2(rng.source.a,rng.source.b);
}

// One SIMD group encodes 32 consecutive positions. Each of its four
// masks preserves the original X-fastest feature iteration order.
kernel void geode_masks(device const GeodeShape *shapes,device const PerlinOctave *oct,device const StackLayer *layers,device uint4 *masks,uint group [[threadgroup_position_in_grid]],uint lane [[thread_index_in_simdgroup]]) {
    device const GeodeShape &shape=shapes[group/GeodeRows];
    uint k=(group%GeodeRows)*32+lane;
    int3 p=geode_point(shape.center.xyz,k);
    Flowers noise{oct,layers};
    float jitter=noise.noise(6,p)*.05f;
    float shell=0;
    for(int i=0;i<shape.center.w;i++) shell+=geode_density(p-shape.points[i].xyz,shape.points[i].w)+jitter;
    bool inside=k<GeodeVolume && shell>=shape.limits.x;
    bool open=shell>=1.f/sqrt(1.7f);
    if(inside && !open && shape.crack.w) {
        int3 d=p-shape.crack.xyz;
        float cut=geode_density(d-int3(0,7,0),2)+geode_density(d-int3(0,5,0),2)+geode_density(d-int3(0,1,0),2)+3.f*jitter;
        open=cut>=shape.limits.w;
    }
    uint bit=1u<<lane;
    uint4 bands=uint4(simd_or(inside?bit:0u),simd_or(open?bit:0u),simd_or(shell>=shape.limits.y?bit:0u),simd_or(inside && !open && shell>=shape.limits.z?bit:0u));
    if(!lane) masks[group]=bands;
}

kernel void place_geodes(constant ulong &seed,constant ulong &zoom,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,device const uchar *cold,device const uint *stamps,device Occupancy *cells,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device atomic_int *emitterY,device const uchar *writers,constant int &wave,device const int2 *chunks,device ColumnAccess *log,device ColumnVersion *pages,device DeepEdits *deep,device atomic_uint *counters,constant WriterLimits &limits,device const uint *jobs,device const uint *indices,device const GeodeShape *shapes,device const uint4 *masks,uint row [[threadgroup_position_in_grid]],uint lane [[thread_index_in_simdgroup]]) {
    int tile=wave< -1?int(jobs[row]):int(row);
    if(wave>=0) {
        int x=wave-3*int(row);
        if(x<0 || x>=domain.z) return;
        tile=tiles[row*domain.z+x];
    }
    if(tile<0 || !writers[tile]) return;
    uint index=indices[tile];
    if(!index) return;
    device const GeodeShape &shape=shapes[index-1];
    Region r{domain,tiles,cols,quarts,zoom,{cells,{sites,overflow,capacity}},stamps};
    FeatureRegion view{r,{log,pages,deep,counters,chunks,limits,wave<0?tile:-1}};
    view.history.lane=lane;
    int invalid=0;
    if(!lane) for(int k=0;k<shape.center.w;k++) {
        int3 p=shape.points[k].xyz;
        uchar s=view.block(view.index(p.xz),p.y);
        if(!s || s==Water || s==Lava || s==Bedrock || s==Ice || s==PackedIce || s==BlueIce) invalid++;
    }
    if(simd_broadcast_first(invalid)>1) return;
    PortalWriter writer{view,cells,emitterY,false,false};
    int3 origin=shape.center.xyz;
    DecorationRandom rng(0);
    rng.source=Rng(shape.random.x,shape.random.y);
    threadgroup uint candidates[GeodeRows];
    masks+=(index-1)*GeodeRows;
    for(uint k=0;k<GeodeVolume;k+=32) {
        uint4 bands=masks[k/32];
        if(!bands.x) {
            if(!lane) candidates[k/32]=0;
            continue;
        }
        int3 p=geode_point(origin,k+lane);
        uint bit=1u<<lane;
        uint draws=bands.w;
        uint budding=0,potential=0;
        for(uint m=draws;m;m&=m-1) {
            if(uniform01(rng)>=.083f) continue;
            budding|=m&-m;
            if(uniform01(rng)<.35f) potential|=m&-m;
        }
        if(!lane) candidates[k/32]=potential;
        if((bands.x&bit) && p.y>=-64) {
            int j=view.index(p.xz);
            if(j>=0 && geode_replaceable(view.block(j,p.y))) {
                uchar s=(bands.y&bit)?Air:!(bands.z&bit)?SmoothBasalt:!(bands.w&bit)?Calcite:(budding&bit)?BuddingAmethyst:Amethyst;
                writer.set(j,p.y,s);
            }
        }
        simdgroup_barrier(mem_flags::mem_device);
    }
    simdgroup_barrier(mem_flags::mem_device|mem_flags::mem_threadgroup);
    if(lane) return;
    int3 directions[6]={int3(0,-1,0),int3(0,1,0),int3(0,0,-1),int3(0,0,1),int3(-1,0,0),int3(1,0,0)};
    for(uint k=0;k<GeodeVolume;k+=32) for(uint m=candidates[k/32];m;m&=m-1) {
        uint size=rng.below(4);
        int3 center=geode_point(origin,k+ctz(m));
        for(uint d=0;d<6;d++) {
            int3 q=center+directions[d];
            int j=view.index(q.xz);
            uchar old=view.block(j,q.y);
            if(old && old!=Water) continue;
            if(j>=0 && q.y>=-64) {
                writer.set(j,q.y,Crystal);
                view.setVariant(j,q.y,Crystal,12*size+(old==Water?6:0)+d);
            }
            break;
        }
    }
}
