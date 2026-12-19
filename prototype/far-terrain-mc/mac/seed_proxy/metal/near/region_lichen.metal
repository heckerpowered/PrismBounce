// Glow lichen is the first feature of step 9. A successful attachment
// consumes a different number of draws. Even a deep chamber cut by the
// current structure writer can therefore change a later surface emitter.
constant int growth_faces[]={1,2,5,3,4}; // ceiling, N, E, S, W
inline void shuffle_faces(thread int *faces,int n,thread DecorationRandom &rng) {
    for(int k=n;k>1;k--) {
        int i=int(rng.below(k)),t=faces[k-1];
        faces[k-1]=faces[i];
        faces[i]=t;
    }
}
inline int growth_order(thread int *faces,int exceptFace,thread DecorationRandom &rng) {
    int n=0;
    for(int i=0;i<5;i++) if(growth_faces[i]!=exceptFace) faces[n++]=growth_faces[i];
    shuffle_faces(faces,n,rng);
    return n;
}

struct Growth {
    FeatureRegion region;
    int2 chunk;
    device Occupancy *cells;
    device atomic_int *emitterY;

    int emitted(int3 p) const {
        int j=region.index(p.xz);
        if(j<0) return 0;
        if(region.history.tile>=0) {
            int slot=region.history.key(j);
            uint v=slot<0?0:region.history.observe(slot);
            if(v) {
                ushort entry=edit_at(region.history.deep,region.history.pages[v].extra,p.y+64);
                if(uchar(entry)==GlowLichen && (entry>>8)>=3) return int(entry>>8)-2;
            }
        }
        return int(region.world.model(j,p.y,GlowLichen))-int(GlowLichen)+1;
    }
    __attribute__((noinline)) uchar state(int3 p) const {
        int j=region.index(p.xz);
        if(j<0 || p.y< -64 || p.y>319) return Air;
        uchar b=region.block(j,p.y);
        if(b!=Dirt && !ore_substrate(b)) return b;
        uint key=region.world.subsurface.minerals.find(j,p.y);
        if(later_ore(j,key,chunk,p.xz) && mineral_state(key)==b) return Stone;
        return b;
    }
    void add(int3 p,uint mask) {
        int j=region.index(p.xz);
        device RegionColumn &c=region.edit(j);
        int h=p.y-c.y;
        if(h>0) {
            if(h<=inline_cover) c.cover[h-1]=GlowLichen;
            c.high=max(c.high,ushort(h));
        } else if(!h) c.soil=GlowLichen;
        else if(h>=-31) c.strata[-h-1]=GlowLichen;
        if(region.history.tile>=0) region.history.store(j,p.y,GlowLichen,false,mask-1);
        else store_lichen(cells,region.world.subsurface.minerals,j,p.y,h,mask);
        atomic_fetch_max_explicit(emitterY+(j>>8),p.y,memory_order_relaxed);
    }
    __attribute__((noinline)) bool attach(int3 p,int f,bool spread) {
        if(p.y< -64 || p.y>319) return false;
        uchar old=state(p);
        if(old!=Air && old!=Water && !lichen_state(old)) return false;
        int mask=lichen_state(old)?emitted(p):0;
        if(mask&(1<<f)) return false;
        int3 q=p+side_offset[f];
        int j=region.index(q.xz);
        if(j<0) return false;
        uchar b=state(q);
        if(spread) {
            // Test the actual model face. Stairs that occupy the same
            // material slot may support different attachment directions.
            uint model=region.model(j,q.y,b);
            if(!(model_flags[model]&(1u<<f))) return false;
        } else {
            if(!(b==Stone || b==Granite || b==Diorite || b==Andesite || b==Deepslate || b==Tuff || b==Sulfur || b==Cinnabar || b==Calcite || b==Dripstone)) return false;
        }
        add(p,uint(mask)|(1u<<f));
        return true;
    }
    void expand(int3 pos,int face,thread DecorationRandom &rng) {
        int order[6]={0,1,2,3,4,5};
        shuffle_faces(order,6,rng);
        int mask=emitted(pos);
        for(int i=0;i<6;i++) {
            int d=order[i];
            if((d>>1)==(face>>1) || (mask&(1<<d))) continue;
            int3 next=pos+side_offset[d];
            if(attach(pos,d,true) || attach(next,face,true) || attach(next+side_offset[face],d^1,true)) return;
        }
    }
    __attribute__((noinline)) bool try_faces(int3 p,thread const int *faces,int n,thread DecorationRandom &rng) {
        for(int k=0;k<n;k++) {
            int face=faces[k];
            if(!attach(p,face,false)) continue;
            if(uniform01(rng)<.5f) expand(p,face,rng);
            return true;
        }
        return false;
    }
    void place(int3 p,thread DecorationRandom &rng) {
        uchar b=state(p);
        if(b!=Air && b!=Water) return;
        int faces[5];
        growth_order(faces,-1,rng);
        if(try_faces(p,faces,5,rng)) return;
        for(int k=0;k<5;k++) {
            int search=faces[k];
            int sides[5];
            int n=growth_order(sides,search^1,rng);
            // In 26.3 the search loop resets its position from the same
            // origin each time. A failed support test consumes no randomness.
            int3 candidate=p+side_offset[search];
            if(try_faces(candidate,sides,n,rng)) return;
        }
    }
};

kernel void region_lichen(constant ulong &seed,constant ulong &zoom,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const uchar *quarts,device const uint *stamps,device Occupancy *cells,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device atomic_int *emitterY,device const uchar *writers,constant int &wave,device const int2 *chunks,device ColumnAccess *log,device ColumnVersion *pages,device DeepEdits *deep,device atomic_uint *counters,constant WriterLimits &limits,device const uint *jobs,device const BiomeRule *rules,uint row [[thread_position_in_grid]]) {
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
    FeatureRegion view{r,{log,pages,deep,counters,chunks,limits,wave<0?tile:-1}};
    Growth growth{view,chunk,cells,emitterY};
    auto rng=grove_stream(seed,chunk,9,0);
    int attempts=104+int(rng.below(54));
    #pragma clang loop unroll(disable)
    for(int i=0;i<attempts;i++) {
        int y=int(rng.below(321))-64;
        int x=int(rng.below(16));
        int z=int(rng.below(16));
        int2 pos=chunk*16+int2(x,z);
        int j=int(tile)*256+z*16+x;
        if(y>view.read(j).oceanFloor-12 || !eligible(rules,r.biome(pos,y),0)) continue;
        growth.place(int3(pos.x,y,pos.y),rng);
    }
}
