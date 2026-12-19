// WorldgenRandom reseeds its underlying bit stream between features.
// The cached second normal belongs to LegacyRandomSource and survives
// setFeatureSeed, including the transition from clusters to single tips.
struct CaveNormal {
    bool pending=false;
    float second=0;

    Wide symmetric(thread DecorationRandom &rng) const {
        uint high=rng.bits(26);
        uint low=rng.bits(27);
        return Wide(int(high)-(1<<25))*Wide(0x1p-25f)+Wide(int(low))*Wide(0x1p-52f);
    }
    __attribute__((noinline)) float draw(thread DecorationRandom &rng) {
        if(pending) { pending=false;return second; }
        Wide x,z,r;
        do {
            x=symmetric(rng);
            z=symmetric(rng);
            r=x*x+z*z;
        } while(r>=Wide(1) || (r.hi==0 && r.lo==0));
        float a=float(r);
        float scale=precise::sqrt(-2.f*precise::log(a)/a);
        second=float(z)*scale;
        pending=true;
        return float(x)*scale;
    }
};

inline bool cave_rock(uchar s) {
    return s==Stone || s==Granite || s==Diorite || s==Andesite || s==Tuff || s==Deepslate;
}
inline bool cave_empty(uchar s) { return s==Air || s==Water; }

// Large formations are placed after geodes and before forest rocks.
// Both roots must be located in the original cavity before either one
// can start writing. Wind is clamped so the footprint fits the halo.
struct CaveWind {
    float2 speed;
    int origin,limit;
    int2 shift(int y) const {
        Wide delta(origin-y);
        int x=mth_floor(Wide(speed.x)*delta);
        int z=mth_floor(Wide(speed.y)*delta);
        return clamp(int2(x,z),int2(-limit),int2(limit));
    }
};
struct LargeFormation {
    int3 root;
    int step,radius;
    float blunt,scale;

    __attribute__((noinline)) int length(float distance) const {
        float r=max(distance,blunt)/float(radius)*.384f;
        float q=precise::pow(r,2.f/3.f);
        float h=.75f*q*q-q-precise::log(r)/3.f;
        return int(max(0.f,scale*h)*float(radius)/.384f);
    }
};

inline bool large_open(uchar s) { return cave_empty(s) || s==Lava; }
// One stream per writer. A pool or a merged tip changes the available
// space for the next attempt, even when the cave is hidden underground.
struct CaveFormation {
    PortalWriter writer;
    device const BiomeRule *rules;
    CaveNormal normal;
    uchar rock;

    // The mineral pass ran in bulk. Only a deposit from this or a
    // later writer hides base stone at step 2. Surface soil, sediment,
    // and noise veins were already present. Their block IDs alone
    // cannot tell us whether the ceiling can support a stalactite.
    bool baseStone(int2 chunk,int2 pos,int j,int y,uchar s) const {
        if(cave_rock(s)) return true;
        if(j<0 || (s!=Dirt && !ore_substrate(s))) return false;
        uint key=writer.region.world.subsurface.minerals.find(j,y);
        return placed_ore(key) && mineral_state(key)==s && ore_rank(j,key)>=writer_rank(chunk,pos);
    }
    bool anchorRock(int2 chunk,int2 pos,int j,int y,uchar s) const {
        return s==Lava || s==Dripstone || baseStone(chunk,pos,j,y,s);
    }
    bool replaceable(uchar s) const {
        return rock==Sulfur ? s==Sulfur || s==Cinnabar : cave_rock(s);
    }
    bool base(uchar s) const { return s==rock || replaceable(s); }
    __attribute__((noinline)) uchar block(int j,int y) const {
        return writer.region.block(j,y);
    }
    __attribute__((noinline)) bool embedded(int2 p,int y,int radius) const {
        if(large_open(block(writer.region.index(p),y))) return false;
        #pragma clang loop unroll(disable)
        for(float a=0.f;a<2.f*M_PI_F;a+=6.f/float(radius)) {
            int2 offset=int2(float2(carve_sin(a,16384),carve_sin(a))*radius);
            if(large_open(block(writer.region.index(p+offset),y))) return false;
        }
        return true;
    }
    __attribute__((noinline)) bool anchor(thread LargeFormation &shape,CaveWind wind) const {
        int j=writer.region.index(shape.root.xz);
        #pragma clang loop unroll(disable)
        while(shape.radius>1) {
            int n=min(10,shape.length(0.f));
            #pragma clang loop unroll(disable)
            for(int k=0;k<n;k++) {
                int y=shape.root.y-shape.step*k;
                if(block(j,y)==Lava) return false;
                if(embedded(shape.root.xz+wind.shift(y),y,shape.radius)) {
                    shape.root.y=y;
                    return true;
                }
            }
            shape.radius/=2;
        }
        return false;
    }
    __attribute__((noinline)) void build(thread DecorationRandom &rng,LargeFormation shape,CaveWind wind,int2 chunk) {
        int radius=shape.radius;
        #pragma clang loop unroll(disable)
        for(int x=-radius;x<=radius;x++) for(int z=-radius;z<=radius;z++) {
            int sq=x*x+z*z;
            if(sq>radius*radius) continue;
            int height=shape.length(precise::sqrt(float(sq)));
            if(!height) continue;
            if(uniform01(rng)<.2f) height=int(float(height)*(.8f+uniform01(rng)*(1.f-.8f)));
            int2 p=shape.root.xz+int2(x,z);
            int here=writer.region.index(p);
            if(here<0) continue;
            int maxY=shape.step>0?writer.region.world.cols[here].y+1:320;
            bool outside=false;
            #pragma clang loop unroll(disable)
            for(int k=0;k<height;k++) {
                int y=shape.root.y+shape.step*k;
                if(y>=maxY || y< -64) break;
                int2 displaced=p+wind.shift(y);
                int j=writer.region.index(displaced);
                uchar s=block(j,y);
                if(large_open(s)) {
                    outside=true;
                    writer.set(j,y,Dripstone);
                } else if(outside && baseStone(chunk,displaced,j,y,s)) break;
            }
        }
    }
    __attribute__((noinline)) void large(ulong seed,int2 chunk) {
        auto rng=grove_stream(seed,chunk,2,3);
        int tries=10+int(rng.below(39));
        #pragma clang loop unroll(disable)
        for(int i=0;i<tries;i++) {
            int x=chunk.x*16+int(rng.below(16));
            int z=chunk.y*16+int(rng.below(16));
            int y=int(rng.below(321))-64;
            int2 p=int2(x,z);
            if(!(rules[writer.region.biome(p,y)].environment&(1u<<14))) continue;
            int j=writer.region.index(p);
            if(!cave_empty(block(j,y))) continue;
            int bottom=y-1,top=y+1;
            #pragma clang loop unroll(disable)
            while(bottom>=y-29 && cave_empty(block(j,bottom))) bottom--;
            #pragma clang loop unroll(disable)
            while(top<=y+29 && cave_empty(block(j,top))) top++;
            int height=top-bottom-1;
            if(height<4 || bottom<y-29 || top>y+29) continue;
            uchar floor=block(j,bottom),ceiling=block(j,top);
            if(!anchorRock(chunk,p,j,bottom,floor) || !anchorRock(chunk,p,j,top,ceiling)) continue;
            int radius=3+int(rng.below(clamp(int(float(height)*.33f),3,16)-2));
            float blunt=.3f+uniform01(rng)*(.9f-.3f);
            float scale=.4f+uniform01(rng)*1.6f;
            LargeFormation down{int3(x,top-1,z),-1,radius,blunt,scale};
            blunt=.4f+uniform01(rng)*.6f;
            scale=.4f+uniform01(rng)*1.6f;
            LargeFormation up{int3(x,bottom+1,z),1,radius,blunt,scale};
            CaveWind wind{float2(0),y,0};
            if(radius>=4 && down.blunt>=.6f && up.blunt>=.6f) {
                float speed=uniform01(rng)*.3f;
                float direction=uniform01(rng)*M_PI_F;
                wind.speed=float2(carve_sin(direction,16384),carve_sin(direction))*speed;
                wind.limit=16-radius;
            }
            bool placeDown=anchor(down,wind);
            bool placeUp=anchor(up,wind);
            if(placeDown) build(rng,down,wind,chunk);
            if(placeUp) build(rng,up,wind,chunk);
        }
    }

    bool replace(int j,int y) {
        if(!replaceable(block(j,y))) return false;
        writer.set(j,y,rock);
        return true;
    }
    __attribute__((noinline)) void patch(int3 p) { replace(writer.region.index(p.xz),p.y); }
    __attribute__((noinline)) void grow(int j,int y,int step,int height,bool merge) {
        if(!height || !base(block(j,y))) return;
        #pragma clang loop unroll(disable)
        for(int i=0;i<height;i++) {
            y+=step;
            bool wet=contains_water(block(j,y));
            uint shape=i==height-1?uint(merge):i==height-2?2u:i==0?4u:3u;
            uint variant=(rock==Sulfur?20u:0u)+(wet?10u:0u)+(step>0?5u:0u)+shape;
            uchar s=wet?WetPointed:Pointed;
            writer.set(j,y,s);
            writer.region.setVariant(j,y,s,variant);
        }
    }
    __attribute__((noinline)) bool pool(int2 p,int j,int y) const {
        uchar floor=block(j,y);
        if(floor==Water || floor==rock || floor==Pointed || floor==WetPointed || contains_water(block(j,y+1))) return false;
        #pragma clang loop unroll(disable)
        for(int f=0;f<6;f++) {
            if(f==1) continue;
            int3 delta=side_offset[f];
            uchar s=block(writer.region.index(p+delta.xz),y+delta.y);
            if(!cave_rock(s) && !contains_water(s)) return false;
        }
        return true;
    }
    bool choose(thread DecorationRandom &rng,float chance) const {
        uint hi=rng.bits(26);
        uint lo=rng.bits(27);
        return (ulong(hi)<<27 | lo)<ulong(chance*0x1p53f);
    }
    int length(thread DecorationRandom &rng,int distance,float density,int limit) {
        if(uniform01(rng)>density) return 0;
        float mean=float(max(0,8-distance)*limit)/16.f;
        return int(clamp(mean+normal.draw(rng)*3.f,0.f,float(limit)));
    }
    __attribute__((noinline)) void column(thread DecorationRandom &rng,int3 p,int distance,float chance,int height,float wetness,float density) {
        int j=writer.region.index(p.xz);
        int y=p.y;
        if(j<0 || !cave_empty(block(j,y))) return;
        int bottom=y-1,top=y+1;
        #pragma clang loop unroll(disable)
        while(bottom>=y-11 && cave_empty(block(j,bottom))) bottom--;
        #pragma clang loop unroll(disable)
        while(top<=y+11 && cave_empty(block(j,top))) top++;
        bool floor=bottom>=y-11,ceiling=top<=y+11;
        if(!floor && !ceiling) return;
        if(uniform01(rng)<wetness && floor && pool(p.xz,j,bottom)) {
            writer.set(j,bottom,Water);
            device RegionColumn &c=writer.region.edit(j);
            if(c.oceanFloor==bottom) c.oceanFloor=short(bottom-1);
            bottom--;
        }
        int down=0,up=0;
        if(choose(rng,chance) && ceiling && block(j,top)!=Lava) {
            int count=2+int(rng.below(3));
            #pragma clang loop unroll(disable)
            for(int i=0;i<count;i++) if(!replace(j,top+i)) break;
            down=length(rng,distance,density,floor?min(top-bottom,height):height);
        }
        if(choose(rng,chance) && floor && block(j,bottom)!=Lava) {
            int count=2+int(rng.below(3));
            #pragma clang loop unroll(disable)
            for(int i=0;i<count;i++) if(!replace(j,bottom-i)) break;
            up=ceiling?max(0,down+int(rng.below(3))-1):length(rng,distance,density,height);
        }
        if(floor && ceiling && top-down<=bottom+up) {
            int lo=max(top-down,bottom+1),hi=min(bottom+up,top-1)+1;
            int split=lo+int(rng.below(hi-lo+1));
            down=top-split;
            up=split-bottom-1;
        }
        bool merge=rng.bits(1) && up && down && up+down==top-bottom-1;
        if(ceiling) grow(j,top,-1,down,merge);
        if(floor) grow(j,bottom,1,up,merge);
    }
    __attribute__((noinline)) void cluster(thread DecorationRandom &rng,int3 p) {
        if(!cave_empty(block(writer.region.index(p.xz),p.y))) return;
        int height=(rock==Sulfur?1:3)+int(rng.below(4));
        float wetness=rock==Sulfur?0.f:clamp(.1f+normal.draw(rng)*.3f,.1f,.9f);
        float density=.3f+uniform01(rng)*(.7f-.3f);
        int width=2+int(rng.below(7));
        int depth=2+int(rng.below(7));
        #pragma clang loop unroll(disable)
        for(int x=-width;x<=width;x++) for(int z=-depth;z<=depth;z++) {
            int border=min(width-abs(x),depth-abs(z));
            float chance=.1f+min(1.f,float(border)/3.f)*.9f;
            column(rng,p+int3(x,0,z),abs(x)+abs(z),chance,height,wetness,density);
        }
    }
    __attribute__((noinline)) void single(thread DecorationRandom &rng,int3 p) {
        int search=rng.below(2)?1:-1;
        int j=writer.region.index(p.xz);
        if(j<0 || !cave_empty(block(j,p.y))) return;
        int y=p.y;
        #pragma clang loop unroll(disable)
        for(int i=0;i<12;i++) {
            y+=search;
            if(y< -64 || y>319) return;
            if(!cave_empty(block(j,y))) break;
        }
        if(!(growth_flags[block(j,y)]&1u)) return;
        p.y=y-search;
        bool above=base(block(j,p.y+1)),below=base(block(j,p.y-1));
        if(!above && !below) return;
        int step=above && (!below || rng.bits(1))?-1:1;
        int3 root=p-int3(0,step,0);
        patch(root);
        int faces[4]={2,5,3,4};
        #pragma clang loop unroll(disable)
        for(int i=0;i<4;i++) {
            if(uniform01(rng)>.7f) continue;
            int3 q=root+side_offset[faces[i]];
            patch(q);
            #pragma clang loop unroll(disable)
            for(int k=0;k<2;k++) {
                if(uniform01(rng)>.5f) break;
                q+=side_offset[rng.below(6)];
                patch(q);
            }
        }
        int height=uniform01(rng)<.2f && cave_empty(block(j,p.y+step))?2:1;
        grow(j,root.y,step,height,false);
    }

    __attribute__((noinline)) void place(ulong seed,int2 chunk,int f) {
        auto rng=grove_stream(seed,chunk,7,f);
        rock=f<4?Sulfur:Dripstone;
        bool scatter=(f&1)!=0;
        int count=scatter?192+int(rng.below(65)):48+int(rng.below(49));
        #pragma clang loop unroll(disable)
        for(int k=0;k<count;k++) {
            int x=chunk.x*16+int(rng.below(16));
            int z=chunk.y*16+int(rng.below(16));
            int y=int(rng.below(321))-64;
            int tries=scatter?1+int(rng.below(5)):1;
            #pragma clang loop unroll(disable)
            for(int i=0;i<tries;i++) {
                int3 p=int3(x,y,z);
                if(scatter) {
                    p.x+=int(clamp(3.f*normal.draw(rng),-10.f,10.f));
                    p.y+=int(clamp(.6f*normal.draw(rng),-2.f,2.f));
                    p.z+=int(clamp(3.f*normal.draw(rng),-10.f,10.f));
                }
                int biome=writer.region.biome(p.xz,p.y);
                if(!(rules[biome].environment&(1u<<(8+f)))) continue;
                if(scatter) single(rng,p);
                else cluster(rng,p);
            }
        }
    }
};

kernel void large_dripstone(constant ulong &seed,constant ulong &zoom,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,device const uchar *cold,device const uint *stamps,device Occupancy *cells,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device atomic_int *emitterY,device const uchar *writers,constant int &wave,device const int2 *chunks,device ColumnAccess *log,device ColumnVersion *pages,device DeepEdits *deep,device atomic_uint *counters,constant WriterLimits &limits,device const uint *jobs,device const BiomeRule *rules,uint row [[thread_position_in_grid]]) {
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
    int2 chunk=chunks[tile];
    uint flags=0;
    #pragma clang loop unroll(disable)
    for(int x=-1;x<=1;x++) for(int z=-1;z<=1;z++) {
        int t=r.tile(chunk+int2(x,z));
        if(t>=0) flags|=cold[t];
    }
    FeatureRegion view{r,{log,pages,deep,counters,chunks,limits,wave<0?tile:-1}};
    if(!(flags&128u)) return;
    CaveFormation formation{{view,cells,emitterY,false,false},rules};
    formation.large(seed,chunk);
}

kernel void place_speleothems(constant ulong &seed,constant ulong &zoom,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,device const uchar *cold,device const uint *stamps,device Occupancy *cells,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device atomic_int *emitterY,device const uchar *writers,constant int &wave,device const int2 *chunks,device ColumnAccess *log,device ColumnVersion *pages,device DeepEdits *deep,device atomic_uint *counters,constant WriterLimits &limits,device const uint *jobs,device const BiomeRule *rules,uint row [[thread_position_in_grid]]) {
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
    int2 chunk=chunks[tile];
    uint flags=0;
    #pragma clang loop unroll(disable)
    for(int x=-1;x<=1;x++) for(int z=-1;z<=1;z++) {
        int t=r.tile(chunk+int2(x,z));
        if(t>=0) flags|=cold[t];
    }
    FeatureRegion view{r,{log,pages,deep,counters,chunks,limits,wave<0?tile:-1}};
    Decoration shore{view,rules,chunk*16,uint4(0),{}};
    #pragma clang loop unroll(disable)
    for(int f=29;f<=32;f++) shore.shore(seed,chunk,f);
    if(!(flags&96u)) return;
    CaveFormation formation{{view,cells,emitterY,false,false},rules};
    // A scattered origin can move past the local biome. Use the union
    // only to skip absent features, then test the actual placement biome.
    #pragma clang loop unroll(disable)
    for(int f=2;f<=5;f++) if(flags&(f<4?32u:64u)) formation.place(seed,chunk,f);
}
