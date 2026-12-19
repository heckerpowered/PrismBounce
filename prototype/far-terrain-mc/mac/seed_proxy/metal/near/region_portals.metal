struct PortalSite {
    int4 origin;   // XYZ, template
    int4 style;    // rotation, mirror, placement, setup row
    int4 bounds;   // projected low and high XZ
};
inline int3 portal_transform(int3 p,int3 size,int turn,bool mirror) {
    if(mirror) p.x=-p.x;
    int3 pivot=int3(size.x/2,0,size.z/2);
    return pivot+city_turn(p-pivot,turn);
}
inline bool portal_support(ColumnMask mask,ColumnCuts removed,int y,bool floor) {
    return original_solid(mask,removed,y) || (!floor && mask.fluid(y));
}

// Use the uncarved columns, just as the structure start queries the noise
// generator rather than the eventual grass, trees or prior surface features.
kernel void portal_sites(constant ulong &world,device const int2 *chunks,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,device const Occupancy *cells,device const uint *removed,device const int4 *table,device PortalSite *starts,device atomic_uint *waves,uint tile [[thread_position_in_grid]]) {
    int2 chunk=chunks[tile];
    int4 config=table[0];
    int2 grid=int2(floor_div(chunk.x,config.x),floor_div(chunk.y,config.x));
    LegacyStream spread(world+ulong(long(grid.x))*341873128712ul+ulong(long(grid.y))*132897987541ul+ulong(config.z));
    int x=grid.x*config.x+spread.below(config.x-config.y);
    int z=grid.y*config.x+spread.below(config.x-config.y);
    if(any(chunk!=int2(x,z))) return;
    Region region{domain,tiles,cols,quarts,0};
    LegacyStream seed(world);
    ulong sx=seed.nextLong(),sz=seed.nextLong();
    ulong local=world^(ulong(long(x))*sx)^(ulong(long(z))*sz);
    LegacyStream pick(local);
    int choices[7]={14,16,18,20,22,24,26};
    for(int n=config.w;n>0;n--) {
        int slot=pick.below(n);
        int setup=choices[slot];
        for(int k=slot;k<n-1;k++) choices[k]=choices[k+1];
        int4 params=table[setup];
        if(params.x==5) continue;
        LegacyStream rng(local);
        int placement=params.x==params.y || rng.unit()<.5f ? params.x : params.y;
        int id=rng.unit()<.05f ? 11+rng.below(3) : 1+rng.below(10);
        int turn=rng.below(4);
        bool mirror=rng.unit()>=.5f;
        int3 size=table[id].xyz;
        int2 first=chunk*16+portal_transform(0,size,turn,mirror).xz;
        int2 last=chunk*16+portal_transform(size-1,size,turn,mirror).xz;
        int2 lo=min(first,last),hi=max(first,last);
        int2 center=lo+(hi-lo+1)/2;
        int at=region.index(center);
        int corners[4]={region.index(lo),region.index(hi),region.index(int2(lo.x,hi.y)),region.index(int2(hi.x,lo.y))};
        if(at<0 || corners[0]<0 || corners[1]<0 || corners[2]<0 || corners[3]<0) continue;
        bool floor=placement==1;
        int y=cols[at].y;
        if(floor) while(y>=-64 && !original_solid(column_mask(cells,at),ColumnCuts{removed,int(at)},y)) y--;
        if(placement==2 || placement==3) {
            int low=placement==2?-49:70;
            int high=y-size.y;
            y=high<=low?high:low+rng.below(high-low+1);
        } else if(placement==4) y+=2+rng.below(7)-size.y;
        for(;y> -49;y--) {
            int support=0;
            for(int j=0;j<4;j++) {
                int index=corners[j];
                if(portal_support(column_mask(cells,index),ColumnCuts{removed,int(index)},y,floor)) support++;
            }
            if(support>=3) break;
        }
        int biome=quarts[tile*1536+16*(clamp(y>>2,-16,79)+16)];
        if(!(uint(table[setup+1][biome>>5])&(1u<<(biome&31)))) continue;
        // The chunk containing the rotated box center places the complete
        // structure, including writes into its neighbors, at its own turn.
        int2 relative=(center>>4)-domain.xy;
        atomic_store_explicit(waves+relative.x+relative.y*3,1u,memory_order_relaxed);
        starts[at/256]={int4(chunk.x*16,y,chunk.y*16,id),int4(turn,int(mirror),placement,setup),int4(lo,hi)};
        return;
    }
}

inline float uniform01(thread DecorationRandom &rng);
constant float portal_probability[]={1,1,1,1,1,1,1,.9f,.9f,.8f,.7f,.6f,.4f,.2f};

struct PortalWriter {
    FeatureRegion region;
    device Occupancy *cells;
    device atomic_int *emitters;
    bool cold,overgrown;

    void set(int j,int y,uchar state) {
        if(j<0 || y< -64 || y>319) return;
        device RegionColumn &c=region.edit(j);
        int d=c.y-y;
        // MAGMA_BLOCK queues the position above it, even when a later
        // template write replaces this block before post-processing.
        if(state==MagmaBlock && (d==0 || d==-1)) c.neighborUpdates|=uchar(64u<<(-d));
        if(state==Lava || state==CryingObsidian || state==MagmaBlock || state==SeaLantern || state==SeaPickle || state==CaveVine || state==CaveVinePlant) atomic_fetch_max_explicit(emitters+j/256,y,memory_order_relaxed);
        if(d<0) {
            region.setCover(j,c,-d-1,state);
            if(state) {
                c.high=max(c.high,ushort(-d));
                if(placement_flags[state]&(1u<<15)) {
                    c.motion=max(c.motion,ushort(-d));
                    if(!(placement_flags[state]&(1u<<14))) c.trunk=max(c.trunk,ushort(-d));
                }
            }
            return;
        }
        // Submerged structure blocks can replace water without touching
        // WORLD_SURFACE. Later OCEAN_FLOOR filters must see them.
        if(placement_flags[state]&(1u<<15)) c.oceanFloor=max(c.oceanFloor,short(y));
        if(region.history.tile<0) publish_structure(cells,region.world.subsurface.minerals,j,y,state,d>=32);
        else if(d>=32) region.history.store(j,y,state,true);
        else region.history.pages[region.history.writable(region.history.key(j),region.world.cols,j)].portal|=1u<<d;
        if(d>=32) return;
        if(contains_water(state)) c.wet|=1u<<d;
        else c.wet&=~(1u<<d);
        if(state && !contains_water(state)) c.rock|=1u<<d;
        else c.rock&=~(1u<<d);
        if(d) c.strata[d-1]=state;
        else c.soil=state;
    }
    static bool replaceable(uchar s) {
        return s!=Air && s!=Obsidian && s!=Lava && s!=Bedrock && s!=Chest;
    }
    void replace(int j,int y,thread DecorationRandom &rng) {
        uchar old=region.block(j,y);
        if(!replaceable(old)) return;
        set(j,y,!cold && uniform01(rng)<.07f ? MagmaBlock : Netherrack);
    }
    void drip(int j,int y,thread DecorationRandom &rng) {
        replace(j,y,rng);
        for(int n=0;n<8 && uniform01(rng)<.5f;n++) replace(j,--y,rng);
    }
    void leaves(int j,int y,thread DecorationRandom &rng) {
        if(uniform01(rng)<.5f && region.block(j,y)==Netherrack && !region.block(j,y+1)) set(j,y+1,JungleLeaves);
    }
    // BlockPos.betweenClosed visits X first. Both the vine direction and the
    // following leaf trial share the structure placement random stream.
    void grow(int4 bounds,int base,int height,bool vines,thread DecorationRandom &rng) {
        const int directions[4]={2,5,3,4};
        const uchar face[4]={VineS,VineW,VineN,VineE};
        for(int z=bounds.y;z<=bounds.w;z++) for(int y=base;y<base+height;y++) for(int x=bounds.x;x<=bounds.z;x++) {
            int2 p=int2(x,z);
            int j=region.index(p);
            uchar s=region.block(j,y);
            if(vines && s && !(s>=VineE && s<=VineN) && s!=VineUp) {
                int k=int(rng.below(4));
                int dir=directions[k];
                int t=region.index(p+side_offset[dir].xz);
                if(!region.block(t,y) && (model_flags[region.model(j,y,s)]&(1u<<(dir^1)))) set(t,y,face[k]);
            }
            if(overgrown) leaves(j,y,rng);
        }
    }
    void spread(int4 bounds,int base,bool floor,bool follow,thread DecorationRandom &rng) {
        int2 size=bounds.zw-bounds.xy+1;
        int2 center=bounds.xy+size/2;
        int adjust=int(rng.below(max(1,8-(size.x+size.y)/4)));
        for(int dx=-13;dx<=13;dx++) for(int dz=-13;dz<=13;dz++) {
            int d=abs(dx)+abs(dz)+adjust;
            if(d>=14) continue;
            uint hi=rng.bits(26),lo=rng.bits(27);
            ulong sample=(ulong(hi)<<27)|ulong(lo);
            if(sample>=ulong(portal_probability[d]*0x1p53f)) continue;
            int j=region.index(center+int2(dx,dz));
            if(j<0) continue;
            device const RegionColumn &c=region.read(j);
            int y=floor?c.terrainFloor:c.y;
            if(!follow) y=min(y,base);
            if(abs(y-base)>3) continue;
            uchar old=region.block(j,y);
            if(!replaceable(old)) continue;
            replace(j,y,rng);
            if(overgrown) leaves(j,y,rng);
            drip(j,y-1,rng);
        }
        for(int x=bounds.x+1;x<bounds.z;x++) for(int z=bounds.y+1;z<bounds.w;z++) {
            int j=region.index(int2(x,z));
            if(region.block(j,base)==Netherrack) drip(j,base-1,rng);
        }
    }
    // Preserve facing and half through the age processor. Position seeds
    // precede mirror and rotation, including both random stair candidates.
    static int age(int3 pos,int code,float moss,bool floor,bool cold,thread DecorationRandom &rng) {
        if(code==-1) { rng.javaLong(); return Chest; }
        if(code<0) return uchar(-code-2);
        LegacyStream draw(ulong(location_hash(pos.x,pos.y,pos.z)));
        float t=draw.unit();
        if(code==GoldBlock && t<.3f) return Air;
        if(code==Obsidian && t<.15f) return CryingObsidian;
        if(code==Lava) return floor ? MagmaBlock : cold ? Netherrack : t<.2f ? MagmaBlock : Lava;
        if(code==Netherrack && !cold && t<.07f) return MagmaBlock;
        if(uchar(code)==BrickStairs && t<.5f) {
            bool mossy=draw.unit()<moss;
            bool second=draw.below(2);
            if(mossy) return second?int(MossySlab+1):(code|(8<<8));
            return uchar((second?BrickSlab:PlainSlab)+1);
        }
        if(code>=BrickSlab && code<ChiseledBrick && t<moss) return uchar(MossySlab+(code-BrickSlab)%3);
        if((code==StoneBrick || code==Stone || code==ChiseledBrick) && t<.5f) {
            int clean=draw.below(4);
            clean+=4*draw.below(2);
            int aged=8+draw.below(4);
            aged+=4*draw.below(2);
            bool mossy=draw.unit()<moss;
            if(draw.below(2)) return BrickStairs|((mossy?aged:clean)<<8);
            return mossy?MossyBrick:CrackedBrick;
        }
        return code;
    }
};

// Surface structures cross chunk borders. Replay only occupied waves,
// before vegetation on their writer and after all earlier neighbors.
kernel void place_portals(constant ulong &world,constant ulong &zoom,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,device const BiomeRule *rules,device const uchar *perm,device const PortalSite *starts,device const int4 *table,device Occupancy *cells,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device atomic_int *emitterY,device const uchar *writers,constant int &wave, device const int2 *chunks, device ColumnAccess *log, device ColumnVersion *pages, device DeepEdits *deep, device atomic_uint *counters, constant WriterLimits &limits, device const uint *jobs, uint row [[thread_position_in_grid]]) {
    uint stride=wave< -1?uint(-1-wave):1;
    if(row&(stride-1)) return;
    int tile=wave< -1?int(jobs[row/stride]):int(row);
    if(wave>=0) {
        int x=wave-3*int(row);
        if(x<0 || x>=domain.z) return;
        tile=tiles[row*domain.z+x];
    }
    if(tile<0 || !writers[tile]) return;
    PortalSite site=starts[tile];
    if(!site.origin.w) return;
    Region r{domain,tiles,cols,quarts,zoom,{cells,{sites,overflow,capacity}}};
    int4 settings=table[site.style.w];
    int3 origin=site.origin.xyz;
    int chunk=r.tile(origin.xz>>4);
    int biome=quarts[chunk*1536+16*(clamp(origin.y>>2,-16,79)+16)];
    float temp=climate_temperature(perm,origin.xz,origin.y,biome,rules[biome].temp);
    FeatureRegion view{r,{log,pages,deep,counters,chunks,limits,wave<0?tile:-1}};
    PortalWriter writer{view,cells,emitterY,bool(settings.z&1) && temp<.15f,bool(settings.z&2)};
    auto rng=grove_stream(world,chunks[tile],0,settings.w);
    int4 shape=table[site.origin.w];
    int count=table[shape.w].x;
    int placement=site.style.z;
    float moss=float(table[site.style.w+1].w)*.01f;
    for(int k=1;k<=count;k++) {
        int4 block=table[shape.w+k];
        if(block.w==Air && placement!=2 && placement!=3) continue;
        int3 p=origin+portal_transform(block.xyz,shape.xyz,site.style.x,site.style.y!=0);
        int j=r.index(p.xz);
        uchar state=uchar(PortalWriter::age(p,block.w,moss,placement==1,writer.cold,rng));
        writer.set(j,p.y,state);
    }
    writer.spread(site.bounds,origin.y,placement==1,placement<=1,rng);
    if(settings.z&6) writer.grow(site.bounds,origin.y,shape.y,bool(settings.z&4),rng);
}

// Stair metadata shares the sparse structure pages. PortalWriter already
// places these blocks in feature order, so their entries are model-only.
kernel void portal_pages(device const int2 *chunks,constant int4 &domain,device const int *tiles,device const PortalSite *starts,device uint *pages,device uint *claimed,device atomic_uint *count,uint tile [[thread_position_in_grid]]) {
    if(claimed[tile]) return;
    Region r{domain,tiles};
    int2 chunk=chunks[tile];
    for(int z=-1;z<=1;z++) for(int x=-1;x<=1;x++) {
        int owner=r.tile(chunk+int2(x,z));
        if(owner<0 || !starts[owner].origin.w) continue;
        int4 box=starts[owner].bounds;
        if(any(box.xy>chunk*16+15) || any(box.zw<chunk*16)) continue;
        claimed[tile]=1;
        pages[atomic_fetch_add_explicit(count,1u,memory_order_relaxed)]=tile;
        return;
    }
}

kernel void portal_stairs(constant int4 &domain,device const int *tiles,device const PortalSite *starts,device const int4 *table,device uint *stamps,device atomic_uint *overflow,uint tile [[thread_position_in_grid]]) {
    PortalSite site=starts[tile];
    if(!site.origin.w) return;
    Region r{domain,tiles};
    int4 shape=table[site.origin.w];
    float moss=float(table[site.style.w+1].w)*.01f;
    DecorationRandom unused(0);
    for(int k=1;k<=table[shape.w].x;k++) {
        int4 b=table[shape.w+k];
        if(b.w<0 || !(uchar(b.w)==BrickStairs || b.w==Stone || b.w==StoneBrick || b.w==ChiseledBrick)) continue;
        int3 p=site.origin.xyz+portal_transform(b.xyz,shape.xyz,site.style.x,site.style.y!=0);
        int j=r.index(p.xz);
        if(j<0 || p.y< -64 || p.y>319) continue;
        int state=PortalWriter::age(p,b.w,moss,false,false,unused);
        if(uchar(state)!=BrickStairs) continue;
        int facing=(state>>8)&3;
        int turn=((site.style.y?-facing:facing)+site.style.x)&3;
        uint model=uint(table[28+(state>>10)][turn]);
        uint base=stamp_base(stamps,j);
        if(!base || stamps[base]+1>=stamp_stride(stamps,uint(j)>>8)) {
            atomic_store_explicit(overflow,1u,memory_order_relaxed);
            return;
        }
        uint next=stamps[base]+1;
        stamps[base+next]=0x80000000u|(uint(p.y+64)<<22)|(uint(BrickStairs)<<14)|model;
        stamps[base]=next;
    }
}
