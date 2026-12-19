// Spring writes use at most the writer's 3x3 neighborhood.
// Six bits per local X,Z, nine for height and eight for the state
// preserve a complete event. Word zero of each list is its length.
inline uint growth_position(int3 p,int2 chunk) {
    uint2 local=uint2(p.xz-chunk*16+16);
    return local.x|(local.y<<6)|(uint(p.y+64)<<12);
}
inline uint growth_event(int3 p,int2 chunk,uint state) {
    return growth_position(p,chunk)|(state<<21);
}
inline int4 growth_value(uint event,int2 chunk) {
    int2 p=chunk*16-16+int2(event&63u,(event>>6)&63u);
    return int4(p.x,int((event>>12)&511u)-64,p.y,event>>21);
}
inline bool growth_match(uint event,uint pos) { return (event&0x1fffffu)==pos; }

// Spring attempts never change their RNG stream. Re-evaluate just the
// neighbor writes, with deterministic Z,X order for cross-tile queries.
constant uint spring_rows=GrowthRows;
inline bool spring_rock(uchar s,int feature) {
    bool ice=s==SnowBlock || s==Powder || s==PackedIce;
    if(feature==2) return ice;
    if(ice) return !feature;
    return s==Stone || s==Granite || s==Diorite || s==Andesite || s==Deepslate || s==Tuff || s==Calcite || s==Dirt;
}
struct SpringWriter {
    Region r;
    int tile;
    int2 chunk;
    device const uint *prior;
    device uint *out;
    int count;
    uchar state(int3 p) const {
        int j=r.index(p.xz);
        if(j<0 || p.y< -64 || p.y>319) return Air;
        uint pos=growth_position(p,p.xz>>4);
        if(j/256==tile) {
            for(int k=1;k<=count;k++) if(growth_match(out[k],pos)) return uchar(out[k]>>21);
        } else {
            int2 other=p.xz>>4;
            if(other.y<chunk.y || (other.y==chunk.y && other.x<chunk.x)) {
                device const uint *events=prior+uint(j/256)*spring_rows;
                for(int k=1;k<=events[0];k++) if(growth_match(events[k],pos)) return uchar(events[k]>>21);
            }
        }
        return r.block(j,p.y);
    }
    void place(int3 p,int feature,device const BiomeRule *rules) {
        if(!spring_rock(state(p+int3(0,1,0)),feature) || !spring_rock(state(p-int3(0,1,0)),feature)) return;
        uchar current=state(p);
        if(current && !spring_rock(current,feature)) return;
        int holes=0;
        for(int f=2;f<6;f++) {
            uchar side=state(p+side_offset[f]);
            if(side==Air) holes++;
            else if(!spring_rock(side,feature)) return;
        }
        if(holes==1 && (rules[r.biome(p.xz,p.y)].environment&(128u<<feature))) out[++count]=growth_event(p,chunk,feature?Lava:Water);
    }
};

kernel void region_springs(constant ulong &world,constant ulong &zoom,device const uchar *quarts,device const BiomeRule *rules,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const int2 *chunks,device const uchar *writers,device const Occupancy *occupancy,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device const uint *prior,device uint *next,device atomic_uint *changed,uint tile [[thread_position_in_grid]]) {
    device uint *result=next+tile*spring_rows;
    result[0]=0;
    if(!writers[tile]) return;
    int2 chunk=chunks[tile];
    Region r{domain,tiles,cols,quarts,zoom,{occupancy,{sites,overflow,capacity}}};
    SpringWriter writer{r,int(tile),chunk,prior,result,0};
    for(int f=0;f<3;f++) {
        auto rng=grove_stream(world,chunk,8,f);
        for(int n=0;n<(f?20:25);n++) {
            int x=chunk.x*16+int(rng.below(16));
            int z=chunk.y*16+int(rng.below(16));
            int y;
            if(!f) y=int(rng.below(257))-64;
            else {
                // VeryBiasedToBottomHeight, inner=8, -64..311 inclusive.
                uint upper=8+rng.below(368);
                uint biased=rng.below(upper);
                y=int(rng.below(biased+8))-64;
            }
            writer.place(int3(x,y,z),f,rules);
        }
    }
    result[0]=writer.count;
    device const uint *old=prior+tile*spring_rows;
    bool different=old[0]!=writer.count;
    for(int k=1;k<=writer.count && !different;k++) different=old[k]!=result[k];
    if(different) atomic_store_explicit(changed,1u,memory_order_relaxed);
}
kernel void publish_springs(device RegionColumn *cols,device Occupancy *occupancy,device const uint *events,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device int *emitterY,uint tile [[thread_position_in_grid]]) {
    device const uint *list=events+tile*spring_rows;
    int highest=max(-80,emitterY[tile]);
    for(int k=1;k<=list[0];k++) {
        // A spring never leaves the chunk. Only its local XZ is needed.
        int4 event=growth_value(list[k],int2(0));
        int3 p=event.xyz;
        uchar state=uchar(event.w);
        int j=int(tile)*256+(p.z&15)*16+(p.x&15);
        device RegionColumn &c=cols[j];
        int d=c.y-p.y;
        if(state==Lava) highest=max(highest,p.y);
        publish_structure(occupancy,{sites,overflow,capacity},j,p.y,state,d>=32);
        if(d<0 || d>=32) continue;
        uint bit=1u<<d;
        if(state==Water) { c.rock&=~bit; c.wet|=bit; }
        else { c.rock|=bit; c.wet&=~bit; }
        if(d) c.strata[d-1]=state;
        else c.soil=state;
    }
    emitterY[tile]=highest;
}
