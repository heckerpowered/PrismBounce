// Trial chambers have two distinct kinds of priority. A shuffled list of
// connectors is stably sorted by selection priority. Successfully placed
// children enter a FIFO per placement priority, highest queue first.
constant int trial_capacity=768;
typedef RigidStart<trial_capacity> TrialStart;

inline void trial_connectors(thread uchar *order,device const int4 *pool,int row,int n,thread LegacyStream &rng) {
    city_shuffle(order,n,rng);
    for(int i=1;i<n;i++) {
        uchar link=order[i];
        int rank=pool[row+3+2*link].w>>2;
        if(!rank) continue;
        int j=i;
        while(j && (pool[row+3+2*order[j-1]].w>>2)<rank) {
            order[j]=order[j-1];
            j--;
        }
        order[j]=link;
    }
}

// A failed attempt tested every rotation and every inlet. Repeating the
// very same piece cannot fit in unchanged space, but it still consumes the
// rotation and four inlet shuffles. Preserve even rare Java rejection draws.
inline void trial_failed_draw(int links,thread LegacyStream &rng) {
    int span=max(links-1,0);
    for(int left=3+4*span;left;left--) {
        uint x=rng.bits(31);
        if(x>0x80000000u-48u) {
            uint n=left>4*span?left-4*span+1:2+(left-1)%span;
            if(x-x%n+n-1>=0x80000000u) rng.below(n);
        }
    }
}

kernel void trial_sites(constant ulong &world,constant int4 &grid,device const int4 *pool,device const PerlinOctave *oct,device const StackLayer *layers,device const int *tree,device TrialStart *trials,device atomic_uint *overflow,uint rowIndex [[thread_position_in_grid]],uint width [[threads_per_simdgroup]]) {
    // Hallways can take thousands of trials. Keep divergent queues on
    // separate SIMD groups, just as for surface villages.
    if(rowIndex%width) return;
    uint i=rowIndex/width;
    int2 cell=grid.xy+int2(i%grid.z,i/grid.z);
    int4 rules=pool[0],config=pool[1];
    LegacyStream spread(world+ulong(long(cell.x))*341873128712ul+ulong(long(cell.y))*132897987541ul+ulong(config.x));
    int cx=cell.x*34+spread.below(22);
    int cz=cell.y*34+spread.below(22);
    device TrialStart &site=trials[i];
    site.info=int4(cx,cz,0,0);
    LegacyStream seed(world);
    ulong sx=seed.nextLong(),sz=seed.nextLong();
    LegacyStream rng(world^(ulong(long(cx))*sx)^(ulong(long(cz))*sz));
    int ground=rules.x+rng.below(rules.y);
    int turn=rng.below(4);
    int row=pool[config.y+1+rng.below(pool[config.y].x)].x;
    int3 base=int3(cx*16,ground-1,cz*16);
    CityPiece first=city_piece(base,pool[row],row,turn,-1);
    int3 center=(first.low.xyz+first.high.xyz)/2;
    center.y=ground;
    if(!pool[2+climate_at_quart(center>>2,oct,layers,tree)].x) return;
    int3 lower=max(center-rules.w,int3(INT_MIN,-64+config.z,INT_MIN));
    int3 upper=min(center+rules.w,int3(INT_MAX,319-config.z,INT_MAX));
    if(first.low.y<lower.y || first.high.y>upper.y) return;
    LegacyStream aliases(sx^ulong(location_hash(base.x,ground,base.z)));
    int3 limits=pool[config.w].xyz,choice;
    for(int k=0;k<3;k++) choice[k]=aliases.below(limits[k]);

    uchar sources[48],targets[48],turns[4];
    ushort order[1248];
    short heads[4]={0,-1,-1,-1},tails[4]={0,-1,-1,-1},next[trial_capacity];
    next[0]=-1;
    site.pieces[0]=first;
    int count=1;
    for(;;) {
        int priority=3;
        while(priority>=0 && heads[priority]<0) priority--;
        if(priority<0) break;
        int parent=heads[priority];
        heads[priority]=next[parent];
        CityPiece src=site.pieces[parent];
        int n=pool[src.origin.w].w;
        trial_connectors(sources,pool,src.origin.w,n,rng);
        for(int k=0;k<n;k++) {
            int link=src.origin.w+2+2*sources[k];
            int4 edge=pool[link+1];
            int group=edge.z;
            if(!group) continue;
            if(group<0) group=pool[-group+1+choice[pool[-group].x]].y;
            int fallback=pool[group].y;
            int primary=src.to.w==rules.z?0:pool[group].x;
            int extra=fallback?pool[fallback].x:0;
            // Both shuffles happen before attempting the first candidate.
            city_shuffle(order,primary,rng);
            city_shuffle(order+primary,extra,rng);
            int orientation=pool[link].w;
            int face=city_direction(orientation&7,src.high.w);
            int up=city_direction((orientation>>3)&7,src.high.w);
            int3 a=src.origin.xyz+city_turn(pool[link].xyz,src.high.w);
            int3 b=a+city_steps[face];
            bool inside=all(b>=src.low.xyz) && all(b<=src.high.xyz);
            int space=inside?parent:src.low.w;
            int3 lo=space<0?lower:site.pieces[space].low.xyz;
            int3 hi=space<0?upper:site.pieces[space].high.xyz;
            uint failed=0;
            bool joined=false;
            for(int q=0;q<primary+extra && !joined;q++) {
                int4 draw=pool[(q<primary?group:fallback)+1+order[q]];
                int id=draw.x;
                if(!id) break;
                int4 shape=pool[id];
                if(q==primary) failed=0;
                uint mask=1u<<draw.y;
                if(failed&mask) {
                    trial_failed_draw(shape.w,rng);
                    continue;
                }
                failed|=mask;
                city_shuffle(turns,4,rng);
                for(int r=0;r<4 && !joined;r++) {
                    int rotation=turns[r];
                    trial_connectors(targets,pool,id,shape.w,rng);
                    for(int t=0;t<shape.w;t++) {
                        int inlet=id+2+2*targets[t];
                        if(edge.y!=pool[inlet+1].x) continue;
                        int flags=pool[inlet].w;
                        int front=city_direction(flags&7,rotation);
                        if(any(city_steps[front]!=-city_steps[face])) continue;
                        if(!(orientation&64) && up!=city_direction((flags>>3)&7,rotation)) continue;
                        int3 origin=b-city_turn(pool[inlet].xyz,rotation);
                        CityPiece child=city_piece(origin,shape,id,rotation,space);
                        if(!fits_city(site.pieces,count,child,lo,hi)) continue;
                        if(count>=trial_capacity) {
                            atomic_store_explicit(overflow,1u,memory_order_relaxed);
                            return;
                        }
                        child.from=int4(b.x,ground,b.z,parent);
                        child.to=int4(a.x,ground-city_steps[face].y,a.z,src.to.w+1);
                        if(child.to.w<=rules.z) {
                            int p=edge.w&3;
                            if(heads[p]<0) heads[p]=count;
                            else next[tails[p]]=count;
                            tails[p]=count;
                            next[count]=-1;
                        }
                        site.pieces[count++]=child;
                        joined=true;
                        break;
                    }
                }
            }
        }
    }
    site.info=int4(cx,cz,count,ground);
}

kernel void trial_slices(device const int2 *chunks,constant int4 &grid,device const TrialStart *trials,device CitySlice *slices,device atomic_uint *overflow,device CityPage *pages,device uint *tiles,device uint *claimed,device atomic_uint *count,uint i [[thread_position_in_grid]]) {
    uint span=rigid_slices(chunks[i],grid,trials,slices[i],overflow,pages,34,true);
    // Trial cells collapse repeated heights. Their inclusive vertical
    // extent bounds the extra records even under a surface structure.
    claimed[i]=span?1+span:0u;
    if(span) {
        tiles[atomic_fetch_add_explicit(count,1u,memory_order_relaxed)]=i;
        atomic_fetch_add_explicit(count+1,span,memory_order_relaxed);
    }
}
