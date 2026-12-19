// The noise material pass is earlier than every placed ore. Its copper
// and iron sites exclude later draws even when the veins are underground.
inline float vein_noise(device const PerlinOctave *oct,device const StackLayer *layers,int key,int3 p,float scale) {
    StackRef2 s=stacks[key];
    return stack_get(layers+s.first,s.count,oct,Wide(p.x)*Wide(scale),Wide(p.y)*Wide(scale),Wide(p.z)*Wide(scale));
}
kernel void vein_lattice(device const int2 *chunks,device const PerlinOctave *oct,device const StackLayer *layers,device float4 *lattice,constant uint &first,uint i [[thread_position_in_grid]]) {
    int2 xz=chunks[first+i/400]*16+int2(i%5,(i/5)%5)*4;
    int3 p=int3(xz.x,int((i/25)%16)*8-64,xz.y);
    lattice[i]=float4(vein_noise(oct,layers,28,p,1.5f),vein_noise(oct,layers,26,p,4.f),vein_noise(oct,layers,27,p,4.f),0);
}
inline float3 vein_lerp(float t,float3 lo,float3 hi) { return lo+t*(hi-lo); }
kernel void noise_veins(device const int2 *chunks,constant ulong &world,device const PerlinOctave *oct,device const StackLayer *layers,device const float4 *lattice,device const Occupancy *occupancy,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device const uint *cuts,constant uint &first,uint id [[thread_position_in_grid]]) {
    int tile=int(first+id/256),band=(id>>4)&15;
    if(band==7 || band==15) return;
    int2 a=int2(id&3,(id>>2)&3);
    device const float4 *v=lattice+id/256*400+band*25+a.x+5*a.y;
    bool copper=band>=8;
    float sign=copper?1.f:-1.f;
    float3 low=INFINITY,high=-INFINITY;
    for(int k=0;k<8;k++) {
        float3 p=v[(k&1)+5*((k>>1)&1)+25*(k>>2)].xyz;
        low=min(low,p);
        high=max(high,p);
    }
    if((copper?high.x:-low.x)<.4f || any(low.yz>.08f) || any(high.yz<-.08f)) return;
    MineralSites dst{sites,overflow,capacity};
    int2 base=chunks[tile]*16+a*4;
    Rng random=DecorationRandom(world).source.fork();
    // The two halves of the vanilla MD5 positional key "minecraft:ore".
    Rng factory=Rng(random.a^0x9b88124de600116dul,random.b^0x2ae68055aa4a7761ul).fork();
    int from=copper?0:-60,to=copper?50:-8;
    for(int dy=0;dy<8;dy++) {
        int y=band*8-64+dy;
        if(y<from || y>=to) continue;
        float penalty=.2f-.01f*float(min(20,min(y-from,to-y)));
        float t=float(dy)*.125f;
        float3 b00=vein_lerp(t,v[0].xyz,v[25].xyz),b01=vein_lerp(t,v[5].xyz,v[30].xyz);
        float3 b10=vein_lerp(t,v[1].xyz,v[26].xyz),b11=vein_lerp(t,v[6].xyz,v[31].xyz);
        if(max(max(sign*b00.x,sign*b01.x),max(sign*b10.x,sign*b11.x))<.4f+penalty) continue;
        for(int dx=0;dx<4;dx++) {
            float3 b0=vein_lerp(float(dx)*.25f,b00,b10);
            float3 b1=vein_lerp(float(dx)*.25f,b01,b11);
            for(int dz=0;dz<4;dz++) {
                float3 field=vein_lerp(float(dz)*.25f,b0,b1);
                if(sign*field.x-.4f<penalty || any(abs(field.yz)>.08f)) continue;
                int3 p=int3(base.x+dx,y,base.y+dz);
                int j=tile*256+(p.z&15)*16+(p.x&15);
                if(column_mask(occupancy,j).bedrock(y) || !carved_solid(column_mask(occupancy,j),ColumnCuts{cuts,int(j)},y)) continue;
                Rng r(factory.a^ulong(location_hash(p.x,y,p.z)),factory.b);
                if(float(r.next()>>40)*0x1p-24f>.7f) continue;
                float richness=clamp(abs(field.x),.4f,.6f)-.3f;
                if(float(r.next()>>40)*0x1p-24f<richness && vein_noise(oct,layers,25,p,1.f)>-.3f) {
                    bool raw=float(r.next()>>40)*0x1p-24f<.02f;
                    uint ore=copper?vein_copper_key:vein_iron_key;
                    dst.access(j,y,raw?(copper?raw_copper_key:raw_iron_key):ore);
                } else dst.access(j,y,copper?granite_key:tuff_key);
            }
        }
    }
}
// The 31 subsurface bytes already describe the exact mineral targets.
// Mark stone positions before reusing only those bytes as priority slots.
// Taller mineshafts can occupy the temporary canopy space. Their claims,
// the top block and deeper material continue to use the sparse table.
// The cell mask is dead when deposit_material finishes. Only keep
// provenance for minerals that can still be read out of order.
constant int ore_scratch=inline_cover-6;
static_assert(ore_scratch>=0 && (19+ore_scratch)%4==0,"mineral scratch alignment");
static_assert(__builtin_offsetof(RegionColumn,strata)%4==0,"unaligned material words");
inline device uint *ore_words(device RegionColumn &c) {
    return reinterpret_cast<device uint *>(c.cover+ore_scratch);
}
inline uint ore_targets(device const RegionColumn &c) {
    return *reinterpret_cast<device const uint *>(c.cover+ore_scratch);
}
inline bool inline_ore(device const RegionColumn &c,int d) {
    return d>0 && d<32 && c.high<=ore_scratch && ((ore_targets(c)>>d)&1u);
}
inline bool mineral_target(device const RegionColumn &c,ColumnMask mask,int y) {
    int d=c.y-y;
    if(!mask.solid(y) || mask.bedrock(y)) return false;
    if(d>=32) return true;
    if(d<=0) return d==0 && c.soil==Stone;
    return c.high<=ore_scratch?inline_ore(c,d):c.strata[d-1]==Stone;
}
inline void mineral_claim(MineralSites sites,device RegionColumn &column,int j,int y,uint key) {
    int d=column.y-y;
    if(!inline_ore(column,d)) {
        sites.access(j,y,key);
        return;
    }
    // The final word also contains neighborUpdates. All atomic updates
    // preserve the other three bytes. No material reader runs in this pass.
    auto slot=reinterpret_cast<device atomic_uint *>(column.strata)+((d-1)>>2);
    uint shift=((d-1)&3)*8;
    uint previous=atomic_load_explicit(slot,memory_order_relaxed);
    while(((previous>>shift)&255)>key) {
        uint next=(previous&~(255u<<shift))|(key<<shift);
        if(atomic_compare_exchange_weak_explicit(slot,&previous,next,memory_order_relaxed,memory_order_relaxed)) break;
    }
}
// Respect the same priority of noise veins, deep surface and structure
// exclusions as MineralSites::access. Read atomically when neighboring
// bytes in the same word may be committed by other decorative veins.
inline uint ore_priority(MineralSites sites,device const RegionColumn &c,int j,int y) {
    uint existing=sites.find(j,y);
    int d=c.y-y;
    if(!inline_ore(c,d) || (existing>=80 && existing<tuff_key)) return existing;
    auto slot=reinterpret_cast<device const atomic_uint *>(c.strata)+((d-1)>>2);
    uint claim=(atomic_load_explicit(slot,memory_order_relaxed)>>(8*((d-1)&3)))&255u;
    if((existing==granite_key || existing==tuff_key) && claim<255) return claim;
    return min(existing,claim);
}

// The largest site searches +/-13, so the maximum over the nine
// neighboring tiles rejects entire airborne attempts. The exact check
// still precedes radius draws. Skipping those draws changes later sites.
// The low and high membership masks bound every possible zoomed
// biome, including the quart selected across a chunk boundary.
struct DepositExtent { int2 heights; uint common,possible; };
static_assert(sizeof(DepositExtent)==16,"mineral bounds");
// Bit 31 is outside the 30 mineral feature flags. A large pillar
// can extend into the next tile. Its zoomed biome may be another
// tile beyond that, so preserve the original substrate for two tiles.
constant uint pillar_domain=1u<<31;
kernel void mineral_tile_height(device RegionColumn *cols,device DepositExtent *highest,device const uchar *quarts,device const uint *membership,device const BiomeRule *rules,uint tile [[threadgroup_position_in_grid]],uint lane [[thread_index_in_simdgroup]],uint width [[threads_per_simdgroup]]) {
    int top=-65,lowest=320;
    for(int k=lane;k<256;k+=width) {
        device RegionColumn &c=cols[tile*256+k];
        if(c.high<=ore_scratch) {
            uint targets=0;
            for(int d=1;d<32 && c.y-d>=-64;d++) if(((c.rock>>d)&1) && c.strata[d-1]==Stone) {
                targets|=1u<<d;
                c.strata[d-1]=255;
            }
            *ore_words(c)=targets;
        }
        top=max(top,int(c.terrainFloor));
        lowest=min(lowest,c.y-31);
    }
    int peak=simd_max(top),base=simd_min(lowest);
    uint common=~0u,possible=0;
    for(int i=lane;i<1536;i+=width) {
        uint biome=quarts[tile*1536+i];
        uint mask=membership[biome];
        if(rules[biome].environment&(1u<<14)) mask|=pillar_domain;
        common&=mask;
        possible|=mask;
    }
    common=simd_and(common);
    possible=simd_or(possible);
    if(!lane) highest[tile]={int2(peak+1,base),common,possible};
}
inline DepositExtent mineral_bounds(thread const Region &region,device const DepositExtent *highest,int2 chunk,device const uint *membership) {
    DepositExtent result{int2(-64,320),~0u,0u};
    for(int x=-1;x<=1;x++) for(int z=-1;z<=1;z++) {
        int i=region.tile(chunk+int2(x,z));
        if(i<0) {
            uint mask=membership[missing_quart_biome];
            result.common&=mask;
            result.possible|=mask;
            continue;
        }
        result.heights.x=max(result.heights.x,highest[i].heights.x);
        result.heights.y=min(result.heights.y,highest[i].heights.y);
        result.common&=highest[i].common;
        result.possible|=highest[i].possible;
    }
    return result;
}
inline bool mineral_height(thread const Region &region,int2 p,int bottom,int extent,int limit) {
    if(extent<=16 && bottom>limit) return false;
    if(bottom<=region.cols[region.index(p)].terrainFloor+1) return true;
    for(int dx=-extent;dx<=extent;dx++) for(int dz=-extent;dz<=extent;dz++) {
        int j=region.index(p+int2(dx,dz));
        if(j>=0 && bottom<=region.cols[j].terrainFloor+1) return true;
    }
    return false;
}
inline float mineral_radius(thread DecorationRandom &rng,float t,int size) {
    uint hi=rng.bits(26),lo=rng.bits(27);
    float u=float(hi)*0x1p-26f+float(lo)*0x1p-53f;
    return .5f+(.5f+.5f*carve_sin(M_PI_F*t))*u*float(size)/16.f;
}
// Centers in one vein are equally spaced on a segment. At i, the
// largest r[j] - abs(i-j)*spacing from either direction bounds the ball
// already covered at that center. The two sweeps cost O(size). Leave
// nearly tangent balls alone: both endpoint Ys are in [-66,384], so
// 1/1024 covers more than 30 float ulps even at the highest endpoint.
inline void mineral_radii(thread DecorationRandom &rng,thread float *radii,int count,float spacing) {
    float covered=0.f;
    for(int i=0;i<count;i++) {
        float radius=mineral_radius(rng,float(i)/count,count);
        radii[i]=covered>radius+0x1p-10f?0.f:radius;
        covered=max(covered,radius)-spacing;
    }
    covered=0.f;
    for(int i=count-1;i>=0;i--) {
        float radius=radii[i];
        if(covered>radius+0x1p-10f) radii[i]=0.f;
        covered=max(covered,radius)-spacing;
    }
}

inline bool mineral_exposed(thread const Region &r,device const Occupancy *m,int3 pos) {
    for(int i=0;i<6;i++) {
        int3 n=pos+side_offset[i];
        int j=r.index(n.xz);
        if(j>=0 && !column_mask(m,j).solid(n.y) && !column_mask(m,j).fluid(n.y) && !r.block(j,n.y)) return true;
    }
    return false;
}

inline int mineral_level(thread DecorationRandom &rng,Vein vein) {
    int range=vein.high-vein.low;
    int y=vein.low+int(rng.below(vein.triangle?range/2+1:range+1));
    if(vein.triangle) y+=int(rng.below(range/2+1));
    return y;
}
inline uint mineral_run(ColumnMask column,int y) {
    if(y< -64) return column.rockWord(0)<<uint(-64-y);
    uint w=uint(y+64)>>5;
    uint shift=y&31;
    return (column.rockWord(w)>>shift)|(shift>20?column.rockWord(w+1)<<(32-shift):0u);
}

// A vein of size 64 covers a strict radius below 12.5 around its
// origin in XZ and heights [-6,+3]. Collapse the union into 24x24
// ten-bit masks. Only one lane tests the materials in each column.
inline void decorate_stone(thread const Region &region,threadgroup atomic_uint *band,thread const float *radii,float2 axis,float y0,float y1,int2 chunk,int2 p,int h,int feature,uint lane) {
    constexpr uint cells=24*24;
    for(uint i=lane;i<cells;i+=WideDepositLanes) atomic_store_explicit(band+i,0u,memory_order_relaxed);
    simdgroup_barrier(mem_flags::mem_threadgroup);
    for(int i=lane;i<64;i+=WideDepositLanes) {
        float radius=radii[i];
        if(!radius) continue;
        float t=float(i)/64.f;
        float2 center=axis*(1.f-2.f*t);
        float cy=mth_lerp(t,y0,y1);
        int2 lower=int2(floor(center-radius)),upper=int2(floor(center+radius));
        for(int dx=lower.x;dx<=upper.x;dx++) for(int dz=lower.y;dz<=upper.y;dz++) {
            float2 off=float2(dx,dz)+.5f-center;
            float margin=radius*radius-dot(off,off);
            if(margin<=0) continue;
            uint bits=0;
            for(int y=max(h-6,int(floor(cy-radius)));y<=min(h+3,int(floor(cy+radius)));y++) {
                float dy=float(y)+.5f-cy;
                if(dy*dy<margin) bits|=1u<<(y-h+6);
            }
            if(bits) atomic_fetch_or_explicit(band+dx+12+24*(dz+12),bits,memory_order_relaxed);
        }
    }
    simdgroup_barrier(mem_flags::mem_threadgroup);
    device const Occupancy *occupancy=region.subsurface.cells;
    MineralSites replacements=region.subsurface.minerals;
    int first=h-6;
    for(uint i=lane;i<cells;i+=WideDepositLanes) {
        uint bits=atomic_load_explicit(band+i,memory_order_relaxed);
        if(!bits) continue;
        int2 target=p+int2(i%24,i/24)-12;
        int j=region.index(target);
        if(j<0) continue;
        device RegionColumn &c=region.cols[j];
        uint rock=mineral_run(column_mask(occupancy,j),first-1);
        bits&=rock>>1;
        if(!bits) continue;
        // The top 32 levels also participate in subsequent decoration.
        // Below them only retain exposed faces and earlier grade changes.
        uint depth=uint(clamp(c.y-31-first,0,10));
        uint buried=bits&((1u<<depth)-1u)&rock&(rock>>2);
        for(int f=2;f<6 && buried;f++) {
            int k=region.index(target+side_offset[f].xz);
            buried&=k<0?0u:mineral_run(column_mask(occupancy,k),first);
        }
        if(first>7 || first+9< -6) bits&=~buried;
        if(!bits) continue;
        uint key=mineral_key(chunk,target,feature,j);
        for(;bits;bits&=bits-1) {
            int y=first+int(ctz(bits));
            if(!mineral_target(c,column_mask(occupancy,j),y)) continue;
            if(y>=-6 && y<8 && deep_rock(c,y)) {
                uint ore=ore_priority(replacements,c,j,y);
                if(placed_ore(ore)) {
                    if(ore_substrate(mineral_state(ore)) && writer_rank(chunk,target)<=ore_rank(j,ore)) replacements.noteGrade(j,y,key);
                    continue;
                }
            }
            if(!(buried&(1u<<ctz(bits)))) mineral_claim(replacements,c,j,y,key);
        }
    }
    simdgroup_barrier(mem_flags::mem_threadgroup);
}

kernel void region_deposits(device const int2 *chunks,constant ulong &world,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device atomic_uint *sites,device const uchar *writers,device const Occupancy *occupancy,device const uchar *quarts,constant ulong &zoom,device const uint *membership,device atomic_uint *overflow,constant uint &capacity,device const DepositExtent *highest,constant uint &first,uint2 work [[thread_position_in_grid]]) {
    threadgroup atomic_uint band[24*24];
    uint lanes=first<WideDeposits?WideDepositLanes:DepositLanes;
    uint lane=work.x&(lanes-1);
    work.x/=lanes;
    if(!writers[work.x]) return;
    int2 chunk=chunks[work.x];
    Vein vein=deposits[first+work.y];
    auto rng=grove_stream(world,chunk,6,vein.feature);
    if(vein.count==1 && uniform01(rng)>=1.f/6.f) return;
    Region region{domain,tiles,cols,quarts,zoom,{occupancy,{sites,overflow,capacity}}};
    MineralSites replacements{sites,overflow,capacity};
    auto area=mineral_bounds(region,highest,chunk,membership);
    uint bit=mineral_bit(vein.feature);
    if(!(area.possible&bit)) return;
    int2 bounds=area.heights;
    bool stone=vein.feature>=2 && vein.feature<=8;
    bool buried=vein.feature==21 || vein.feature==23;
    float spread=vein.size*.125f;
    int maxRadius=int(ceil(vein.size*.0625f+.5f));
    int extent=int(ceil(spread))+maxRadius;
    if(extent<=16 && vein.low-maxRadius-2>bounds.x) return;
    for(int v=0;v<vein.count;v++) {
        int x=int(rng.below(16));
        int z=int(rng.below(16));
        int2 p=chunk*16+int2(x,z);
        int h=mineral_level(rng,vein);
        if(!(area.common&bit) && !(membership[region.biome(p,h)]&bit)) continue;
        float angle=uniform01(rng)*M_PI_F;
        float2 axis=spread*float2(sin(angle),cos(angle));
        float y0=float(h-2+int(rng.below(3)));
        float y1=float(h-2+int(rng.below(3)));
        if(!mineral_height(region,p,h-maxRadius-2,extent,bounds.x)) continue;
        // Even below the world the height probe may succeed. Advance
        // all radii so the next attempt starts from the same RNG state.
        if(h+maxRadius< -64) {
            if(v+1<vein.count) for(int i=0;i<2*vein.size;i++) rng.source.next();
            continue;
        }
        // Consume every radius draw, including redundant spheres. Buried
        // veins with probabilistic discards have a separate ordered path.
        float radii[64];
        mineral_radii(rng,radii,vein.size,length(float3(axis*2.f,y1-y0))/vein.size);
        if(stone) {
            decorate_stone(region,band,radii,axis,y0,y1,chunk,p,h,vein.feature,lane);
            continue;
        }
        // All lanes advance the same stream. After the last radius
        // there are no more placement-dependent draws in this feature.
        // Claims for a vein use the same owner and priority at each site.
        for(int i=int(lane);i<vein.size;i+=lanes) {
            float radius=radii[i];
            if(!radius) continue;
            float t=float(i)/vein.size;
            float2 center=axis*(1.f-2.f*t);
            float cy=mth_lerp(t,y0,y1);
            int2 lower=int2(floor(center-radius)),upper=int2(floor(center+radius));
            for(int dx=lower.x;dx<=upper.x;dx++) for(int dz=lower.y;dz<=upper.y;dz++) {
                float2 off=float2(dx,dz)+.5f-center;
                float margin=radius*radius-dot(off,off);
                if(margin<=0) continue;
                int2 target=p+int2(dx,dz);
                int j=region.index(target);
                if(j<0) continue;
                for(int y=max(-64,int(floor(cy-radius)));y<=min(cols[j].y,int(floor(cy+radius)));y++) {
                    float dy=float(y)+.5f-cy;
                    if(dy*dy>=margin || !mineral_target(cols[j],column_mask(occupancy,j),y)) continue;
                    int3 at=int3(target.x,y,target.y);
                    if(buried && mineral_exposed(region,occupancy,at)) continue;
                    uint key=mineral_key(chunk,target,vein.feature,j);
                    mineral_claim(replacements,cols[j],j,y,key);
                }
            }
        }
    }
}

// A claim packs ten column bits, nine signed-height bits and thirteen
// conflict bits. Each of four writers stores none, coal, gold or diamond.
// Only writers 1..3 can depend on an earlier writer. Two bits suffice
// for the previous cutoff: both 'writer 3' and 'no winner' block nobody.
struct OreClaims {
    device atomic_uint *entries;
    device atomic_uint *overflow;

    static uint column(uint offset,uint entry) { return (offset/OreClaimSlots)*1024+(entry>>22); }
    static int writer(uint j,uint owner,device const int2 *chunks,constant int4 &domain,device const int *tiles) {
        uint k=ore_writer(j,owner);
        int2 p=chunks[j>>8]-domain.xy+int2(k%3,k/3)-1;
        return tiles[p.y*domain.z+p.x];
    }
    static uint watch(uint owner) { return (128u<<owner)&0x700u; }
    static uint cutoff(uint entry) { return ctz((entry&255u)|64u)>>1; }
    device atomic_uint *observe(uint j,int y,uint owner) const {
        uint site=((j&1023u)<<9)+uint(y+64);
        uint at=uint((ulong(site*0x9e3779b9u)*OreClaimSlots)>>32);
        device atomic_uint *shard=entries+(j>>10)*OreClaimSlots;
        uint initial=(site<<13)|(3u<<11);
        for(uint probe=0;probe<2048;probe++) {
            device atomic_uint *slot=shard+((at+probe)&(OreClaimSlots-1));
            uint prev=atomic_load_explicit(slot,memory_order_relaxed);
            while(prev==0xffffffffu || (prev>>13)==site) {
                uint next=(prev==0xffffffffu?initial:prev)|watch(owner);
                if(prev==next || atomic_compare_exchange_weak_explicit(slot,&prev,next,memory_order_relaxed,memory_order_relaxed)) {
                    if((next&(3u<<(2*owner))) || ((next>>11)&3u)<owner) return nullptr;
                    return slot;
                }
            }
        }
        atomic_store_explicit(overflow,1u,memory_order_relaxed);
        return nullptr;
    }
};
static_assert(OreClaimTiles==4 && (OreClaimSlots&(OreClaimSlots-1))==0,"ore shard layout");

// Re-run a reader only if an earlier exclusion changed. Its own earlier
// feature wins immediately within the pass. Cross-writer dependencies
// always point backward in the vanilla order, so the fixed point is unique.
kernel void ore_readers(device uint *claims,device const int2 *chunks,constant int4 &domain,device const int *tiles,device atomic_uint *active,device uint *jobs,device atomic_uint &count,uint i [[thread_position_in_grid]]) {
    uint entry=claims[i];
    if(entry==0xffffffffu) return;
    uint old=(entry>>11)&3u,next=OreClaims::cutoff(entry);
    if(old==next) return;
    uint changed=((entry>>7)&14u)&((14u<<old)^(14u<<next));
    uint j=OreClaims::column(i,entry);
    for(uint bits=changed;bits;bits&=bits-1) {
        int tile=OreClaims::writer(j,ctz(bits),chunks,domain,tiles);
        if(!atomic_exchange_explicit(active+tile,1u,memory_order_relaxed)) jobs[atomic_fetch_add_explicit(&count,1u,memory_order_relaxed)]=tile;
    }
    claims[i]=(entry&~0x1800u)|(next<<11);
}

// Retain every stable writer. Never remove a key, since other keys
// may have probed past it even when all of its writers were rejected.
kernel void ore_prepare(device uint *claims,device const int2 *chunks,constant int4 &domain,device const int *tiles,device const uint *active,uint i [[thread_position_in_grid]]) {
    uint entry=claims[i];
    if(entry==0xffffffffu) return;
    uint j=OreClaims::column(i,entry);
    uint remove=0;
    uint readers=((entry>>7)&14u)|uint((entry&3u)!=0);
    for(uint bits=readers;bits;bits&=bits-1) {
        uint owner=ctz(bits);
        int tile=OreClaims::writer(j,owner,chunks,domain,tiles);
        if(active[tile]) remove|=OreClaims::watch(owner)|(3u<<(owner*2));
    }
    if(remove) claims[i]=entry&~remove;
}

kernel void publish_ores(device const uint *claims,device RegionColumn *cols,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,uint i [[thread_position_in_grid]]) {
    uint entry=claims[i];
    if(entry==0xffffffffu || !(entry&255u)) return;
    uint j=OreClaims::column(i,entry);
    int y=int((entry>>13)&511)-64;
    uint owner=OreClaims::cutoff(entry);
    uint kind=(entry>>(2*owner))&3u;
    mineral_claim({sites,overflow,capacity},cols[j],j,y,(owner+1)*16+2*kind+1);
}

// Consume all radii before the first material-dependent draw. Visit
// distinct cells in sphere,X,Y,Z order, including earlier rejected sites.
kernel void dependent_deposits(constant ulong &world,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device atomic_uint *sites,device const uchar *writers,device const Occupancy *occupancy,device const uchar *quarts,constant ulong &zoom,device const uint *membership,device atomic_uint *overflow,constant uint &capacity,device const int2 *chunks,device atomic_uint *claims,device const DepositExtent *highest,device const uint *jobs,constant uint &round,uint index [[thread_position_in_grid]]) {
    uint tile=round?jobs[index]:index;
    if(!writers[tile]) return;
    int2 chunk=chunks[tile];
    OreClaims current{claims,overflow};
    Region r{domain,tiles,cols,quarts,zoom,{occupancy,{sites,overflow,capacity}}};
    MineralSites replacements{sites,overflow,capacity};
    auto area=mineral_bounds(r,highest,chunk,membership);
    for(int k=0;k<DependentDeposits;k++) {
        Vein vein=deposits[WideDeposits+NarrowDeposits+k];
        uint bit=mineral_bit(vein.feature);
        if(!(area.possible&bit)) continue;
        auto rng=grove_stream(world,chunk,6,vein.feature);
        if(vein.feature==15 && !rng.below(2)) continue;
        if(vein.feature==20 && uniform01(rng)>=1.f/9.f) continue;
        float discard=vein.feature==20?.7f:.5f;
        uint kind=vein.feature==10?1u:vein.feature<=15?2u:3u;
        float spread=vein.size*.125f;
        int maxRadius=int(ceil(vein.size*.0625f+.5f));
        int extent=int(ceil(spread))+maxRadius;
        #pragma clang loop unroll(disable)
        for(int v=0;v<vein.count;v++) {
            int px=int(rng.below(16));
            int pz=int(rng.below(16));
            int2 p=chunk*16+int2(px,pz);
            int y=mineral_level(rng,vein);
            if(!(area.common&bit) && !(membership[r.biome(p,y)]&bit)) continue;
            float angle=uniform01(rng)*M_PI_F;
            float2 axis=spread*float2(sin(angle),cos(angle));
            float y0=float(int(rng.below(3))-2);
            float y1=float(int(rng.below(3))-2);
            if(!mineral_height(r,p,y-maxRadius-2,extent,area.heights.x)) continue;
            float4 balls[17];
            #pragma clang loop unroll(disable)
            for(int i=0;i<vein.size;i++) {
                float t=float(i)/vein.size;
                float2 d=axis*(1.f-2.f*t);
                balls[i]=float4(d.x,mth_lerp(t,y0,y1),d.y,mineral_radius(rng,t,vein.size));
            }
            #pragma clang loop unroll(disable)
            for(int i=0;i+1<vein.size;i++) {
                if(balls[i].w<=0) continue;
                for(int k=i+1;k<vein.size;k++) {
                    if(balls[k].w<=0) continue;
                    float4 d=balls[i]-balls[k];
                    if(d.w*d.w>dot(d.xyz,d.xyz)) balls[d.w>0? k:i].w=-1;
                }
            }
            uint seen[25]={};
            #pragma clang loop unroll(disable)
            for(int i=0;i<vein.size;i++) {
                float4 s=balls[i];
                if(s.w<0) continue;
                int3 lo=int3(floor(s.xyz-s.w)), hi=int3(floor(s.xyz+s.w));
                for(int dx=lo.x;dx<=hi.x;dx++) for(int dy=lo.y;dy<=hi.y;dy++) for(int dz=lo.z;dz<=hi.z;dz++) {
                    int3 off=int3(dx,dy,dz);
                    float3 delta=float3(off)+.5f-s.xyz;
                    if(dot(delta,delta)>=s.w*s.w) continue;
                    int id=dx+5+(dy+4)*10+(dz+5)*80;
                    uint bit=1u<<(id&31);
                    if(seen[id>>5]&bit) continue;
                    seen[id>>5]|=bit;
                    int3 at=int3(p.x,y,p.y)+off;
                    int j=r.index(at.xz);
                    if(at.y< -64 || at.y>319 || j<0 || !mineral_target(cols[j],column_mask(occupancy,j),at.y)) continue;
                    uint key=mineral_key(chunk,at.xz,vein.feature,j);
                    uint existing=ore_priority(replacements,cols[j],j,at.y);
                    if(existing<=key || (existing>=80 && existing<tuff_key)) continue;
                    uint owner=(key>>4)-1u;
                    device atomic_uint *slot=current.observe(j,at.y,owner);
                    if(!slot) continue;
                    if(uniform01(rng)<discard && mineral_exposed(r,occupancy,at)) {
                        // The two height predicates for tuff overlap on [0,8].
                        if(at.y<0 || at.y>8 || mineral_state(existing)!=Tuff || uniform01(rng)<discard) continue;
                    }
                    atomic_fetch_or_explicit(slot,kind<<(2*owner),memory_order_relaxed);
                }
            }
        }
    }
}
kernel void deposit_material(device RegionColumn *cols,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device const DepositExtent *highest,device const int2 *chunks,constant int4 &domain,device const int *tiles,uint j [[thread_position_in_grid]]) {
    device RegionColumn &c=cols[j];
    MineralSites replacements{sites,overflow,capacity};
    // Buried edits keep the writer rank in the sparse site. Keep the same
    // provenance inside the material window when a cave patch can reach it.
    bool cave=false;
    for(int k=0;k<25 && !cave;k++) {
        int2 delta=int2(k%5,k/5)-2;
        int2 pos=chunks[j>>8]+delta-domain.xy;
        if(any(pos<0) || any(pos>=domain.zw)) continue;
        int tile=tiles[pos.y*domain.z+pos.x];
        uint mask=pillar_domain|(all(abs(delta)<=1)?1u<<27:0u);
        cave=tile>=0 && (highest[tile].possible&mask);
    }
    for(int d=0;d<32 && c.y-d>=-64;d++) {
        if(!((c.rock>>d)&1)) continue;
        bool staged=inline_ore(c,d);
        if(!staged && (d==0?c.soil:c.strata[d-1])!=Stone) continue;
        uint key=ore_priority(replacements,c,j,c.y-d);
        uchar state=key==255 && deep_rock(c,c.y-d)?uchar(Deepslate):mineral_state(key);
        if(d==0) c.soil=state;
        else c.strata[d-1]=state;
        if(!staged || !placed_ore(key)) continue;
        // Three blocks include the search, spread and support halo.
        // An origin to the west or north can observe base stone before
        // this tile gets its own turn in the decoration sequence.
        uint earliest=4u-uint((j&15u)<3u)-3u*uint(((j>>4)&15u)<3u);
        if(cave || ore_rank(j,key)>earliest) replacements.access(j,c.y-d,key);
    }
    if(c.high<=ore_scratch) *ore_words(c)=0;
}

// A magma patch starts in a flooded opening below the original ocean floor.
// Its RNG advances for all 27 cells, including those with an exposed side.
struct MagmaPatch {
    thread PortalWriter &writer;
    device const StateInfo *info;

    bool covered(int j,int y,int face) const {
        if(j<0) return false;
        uchar state=writer.region.block(j,y);
        uint model=writer.region.model(j,y,state);
        return (info[model].renderFlags&(16<<face))!=0;
    }
    void place(int2 p,int floor,thread DecorationRandom &rng) const {
        for(int dz=-1;dz<=1;dz++) for(int y=floor-1;y<=floor+1;y++) for(int dx=-1;dx<=1;dx++) {
            if(uniform01(rng)>=.5f) continue;
            int2 q=p+int2(dx,dz);
            int j=writer.region.index(q);
            if(j<0) continue;
            uchar state=writer.region.block(j,y);
            if(state==Water || state==Air || !covered(j,y-1,0)) continue;
            if(!covered(writer.region.index(q+int2(0,-1)),y,2) || !covered(writer.region.index(q+int2(0,1)),y,3)) continue;
            if(!covered(writer.region.index(q+int2(-1,0)),y,4) || !covered(writer.region.index(q+int2(1,0)),y,5)) continue;
            writer.set(j,y,MagmaBlock);
        }
    }
};

kernel void underwater_magma(constant ulong &world,constant ulong &zoom,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,device const uint *minerals,device const StateInfo *info,device const uint *stamps,device Occupancy *cells,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device atomic_int *emitterY,device const uchar *writers,constant int &wave,device const int2 *chunks,device ColumnAccess *log,device ColumnVersion *pages,device DeepEdits *deep,device atomic_uint *counters,constant WriterLimits &limits,device const uint *jobs,uint row [[thread_position_in_grid]]) {
    uint stride=wave< -1?uint(-1-wave):1;
    if(row&(stride-1)) return;
    int tile=wave< -1?int(jobs[row/stride]):int(row);
    if(wave>=0) {
        int x=wave-3*int(row);
        if(x<0 || x>=domain.z) return;
        tile=tiles[row*domain.z+x];
    }
    if(tile<0 || !writers[tile]) return;
    Region r{domain,tiles,cols,quarts,zoom,{cells,{sites,overflow,capacity}},stamps};
    FeatureRegion view{r,{log,pages,deep,counters,chunks,limits,wave<0?tile:-1}};
    PortalWriter writer{view,cells,emitterY,false,false};
    MagmaPatch patch{writer,info};
    int2 chunk=chunks[tile];
    auto rng=grove_stream(world,chunk,6,26);
    int count=44+int(rng.below(9));
    for(int i=0;i<count;i++) {
        int x=int(rng.below(16));
        int z=int(rng.below(16));
        int y=int(rng.below(321))-64;
        int j=tile*256+z*16+x;
        if(y>=cols[j].terrainFloor || view.block(j,y)!=Water) continue;
        int2 p=chunk*16+int2(x,z);
        if(!(minerals[r.biome(p,y)]&(1u<<26))) continue;
        int floor=y-1;
        while(floor>=y-4 && view.block(j,floor)==Water) floor--;
        if(floor>=y-4) patch.place(p,floor,rng);
    }
}
