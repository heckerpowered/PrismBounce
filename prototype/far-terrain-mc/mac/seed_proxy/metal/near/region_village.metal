// Villages use a different pool projection from ancient cities. Roads sample
// the unmodified noise surface. Rigid pieces and junctions subsequently
// change that surface, including in chunks with no visible buildings.
inline LegacyStream village_random(ulong world,int2 chunk) {
    LegacyStream base(world);
    ulong x=base.nextLong(),z=base.nextLong();
    return LegacyStream(world^(ulong(long(chunk.x))*x)^(ulong(long(chunk.y))*z));
}

inline int2 spread_candidate(ulong world,int2 cell,int4 config) {
    LegacyStream spread(world+ulong(long(cell.x))*341873128712ul+ulong(long(cell.y))*132897987541ul+ulong(config.z));
    int x=spread.below(config.x-config.y);
    int z=spread.below(config.x-config.y);
    return cell*config.x+int2(x,z);
}

// The exclusion zone tests village placement, even when the candidate's
// biome would reject its start. A cell contributes at most one candidate.
inline bool outpost_allowed(ulong world,int2 chunk,int4 exclusion,int divisor) {
    int seed=(chunk.x>>4)^((chunk.y>>4)*16);
    LegacyStream roll(world^ulong(long(seed)));
    roll.bits(32);
    if(roll.below(divisor)) return false;
    int2 low=chunk-exclusion.w,high=chunk+exclusion.w;
    for(int z=floor_div(low.y,exclusion.x);z<=floor_div(high.y,exclusion.x);z++) {
        for(int x=floor_div(low.x,exclusion.x);x<=floor_div(high.x,exclusion.x);x++) {
            int2 village=spread_candidate(world,int2(x,z),exclusion);
            if(all(abs(chunk-village)<=exclusion.w)) return false;
        }
    }
    return true;
}

kernel void village_candidates(constant ulong &world,constant int4 &grid,device const int4 *pools,device int4 *candidates,device int2 *centers,uint i [[thread_position_in_grid]]) {
    int4 config=pools[0];
    int cell=int(i)/config.w,style=int(i)%config.w;
    int2 pos=grid.xy+int2(cell%grid.z,cell/grid.z);
    int2 chunk=spread_candidate(world,pos,config);
    LegacyStream rng=village_random(world,chunk);
    int turn=rng.below(4);
    int pool=pools[2+style].x;
    int row=pools[pool+1+rng.below(pools[pool].x)].x;
    CityPiece root=city_piece(int3(chunk.x*16,0,chunk.y*16),pools[row],row,turn,-1);
    centers[i]=(root.low.xz+root.high.xz)/2;
    candidates[i]=int4(chunk,turn,row);
}

kernel void village_starts(constant ulong &world,device const int4 *pools,device const int4 *candidates,device const int2 *centers,device const int *solid,device const PerlinOctave *oct,device const StackLayer *layers,device const int *tree,device CityStart *villages,device atomic_uint *count,device uint *active,uint i [[thread_position_in_grid]]) {
    device CityStart &site=villages[i];
    int n=pools[0].w,start=n*int(i);
    int2 chunk=candidates[start].xy;
    site.info=int4(chunk,0,0);
    int styles[24];
    for(int j=0;j<n;j++) styles[j]=j;
    LegacyStream rng=village_random(world,chunk);
    while(n) {
        int slot=rng.below(n),style=styles[slot];
        int index=start+style;
        int2 center=centers[index];
        int4 entry=pools[2+style];
        bool masked=entry.y<0;
        if(masked && !entry.z && !outpost_allowed(world,chunk,pools[1-entry.y],pools[2-entry.y].x)) return;
        int y=max(63,solid[index]+1)+(masked?entry.z:0);
        int biome=climate_at_quart(int3(center.x,y,center.y)>>2,oct,layers,tree);
        bool admitted=masked?(uint(pools[-entry.y][biome>>5])&(1u<<(biome&31)))!=0:any(entry.yz==biome);
        if(admitted) {
            int4 spec=candidates[index];
            CityPiece first=city_piece(int3(chunk.x*16,y-1,chunk.y*16),pools[spec.w],spec.w,spec.z,-1);
            first.to.w=1<<8;
            site.pieces[0]=first;
            site.info=int4(chunk,1,style);
            active[atomic_fetch_add_explicit(count,1u,memory_order_relaxed)]=i;
            return;
        }
        n--;
        for(int j=slot;j<n;j++) styles[j]=styles[j+1];
    }
}

kernel void village_queries(device const int4 *pools,device const CityStart *villages,device const uint *active,device int2 *samples,uint i [[thread_position_in_grid]]) {
    int radius=pools[1].z,side=radius*2+1;
    int site=active[int(i)/(side*side)];
    samples[i]=villages[site].info.xy*16+4*(int2(int(i)%side,int(i)/side%side)-radius);
}

inline float village_level(device const float *base,int stride,float2 t) {
    float left=mth_lerp(t.y,base[0],base[stride]);
    float right=mth_lerp(t.y,base[245],base[stride+245]);
    return mth_lerp(t.x,left,right);
}

// The XZ knot lattice is shared by every potential road attachment. No
// sections, templates from a saved world, or previous height maps are read.
kernel void village_heights(device const int4 *pools,device const float *knots,device short *heights,uint i [[thread_position_in_grid]]) {
    int halfWidth=pools[1].z;
    int side=halfWidth*2+1,span=halfWidth*8;
    int2 p=int2(int(i)%span,int(i)/span%span);
    int index=(int(i)/(span*span)*side+(p.y>>2))*side+(p.x>>2);
    device const float *row=knots+index*245;
    float2 t=float2(p&3)*.25f;
    heights[i]=63;
    float top=village_level(row+240,side*245,t);
    for(int band=47;band>=15;band--) {
        device const float *a=row+band*5;
        float bottom=village_level(a,side*245,t);
        if(max(top,bottom)>0.f) {
            float low[4],high[4];
            for(int c=0;c<4;c++) {
                low[c]=village_level(a+c+1,side*245,t);
                high[c]=village_level(a+c+6,side*245,t);
            }
            for(int h=7;h>=0;h--) {
                float dy=float(h)*.125f;
                if(mth_lerp(dy,bottom,top)<=0.f) continue;
                float v[4];
                for(int c=0;c<4;c++) v[c]=mth_lerp(dy,low[c],high[c]);
                if((v[0]>=-1000000.f && v[0]<0.f) || v[1]+1.5f*max(abs(v[2]),abs(v[3]))>0.f) {
                    heights[i]=short(max(63,band*8+h-63));
                    return;
                }
            }
        }
        top=bottom;
    }
}

inline bool village_matches(int face,int4 edge,int rotation,int front,int4 inlet,int turn) {
    if(inlet.x && inlet.x!=edge.y) return false;
    if(any(city_steps[city_direction(front,turn)]!=-city_steps[face])) return false;
    int up=inlet.w<0?-1-inlet.w:inlet.w;
    return edge.w<0 || city_direction(edge.w,rotation)==city_direction(up,turn);
}

// One deterministic queue per start. The low byte of to.w holds the
// expansion depth and the signed upper bits hold the ground-level delta.
kernel void village_layout(constant ulong &world,device const int4 *pools,device CityStart *villages,device const uint *active,device const short *heights,device atomic_uint *overflow,uint rowIndex [[thread_position_in_grid]],uint width [[threads_per_simdgroup]]) {
    // Each queue can try a very different number of connectors. Separating
    // starts avoids serializing these queues in a divergent SIMD group.
    if(rowIndex%width) return;
    uint i=rowIndex/width;
    device CityStart &site=villages[active[i]];
    int2 chunk=site.info.xy;
    int4 config=pools[1];
    int span=config.z*8;
    LegacyStream rng=village_random(world,chunk);
    int root=pools[2+site.info.w].x;
    rng.below(4);
    rng.below(pools[root].x);
    CityPiece first=site.pieces[0];
    int3 center=(first.low.xyz+first.high.xyz)/2;
    center.y=first.low.y+1;
    int3 lower=max(center-config.y,int3(INT_MIN,-64,INT_MIN));
    int3 upper=min(center+config.y,int3(INT_MAX,319,INT_MAX));
    int sources[32],targets[32],turns[4],draws[512],fallback[512];
    int count=1;
    for(int parent=0;parent<count;parent++) {
        CityPiece source=site.pieces[parent];
        int depth=source.to.w&255,ground=source.to.w>>8;
        if(depth>config.x) continue;
        int row=source.origin.w;
        bool rigid=pools[row+1].x;
        city_shuffle(sources,pools[row].w,rng);
        for(int k=0;k<pools[row].w;k++) {
            int link=row+2+2*sources[k];
            int4 out=pools[link],edge=pools[link+1];
            if(!edge.z) continue;
            int face=city_direction(out.w,source.high.w);
            int3 from=source.origin.xyz+city_turn(out.xyz,source.high.w);
            int3 to=from+city_steps[face];
            bool inside=all(to>=source.low.xyz) && all(to<=source.high.xyz);
            int space=inside?parent:source.low.w;
            int3 lo=space<0?lower:site.pieces[space].low.xyz;
            int3 hi=space<0?upper:site.pieces[space].high.xyz;
            int n=depth==config.x?0:pools[edge.z].x;
            int extra=pools[edge.z].y,m=extra?pools[extra].x:0;
            city_shuffle(draws,n,rng);
            city_shuffle(fallback,m,rng);
            bool joined=false;
            for(int q=0;q<n+m && !joined;q++) {
                int id=pools[1+(q<n?edge.z+draws[q]:extra+fallback[q-n])].x;
                if(!id) break;
                int4 spec=pools[id];
                bool targetRigid=pools[id+1].x;
                city_shuffle(turns,4,rng);
                for(int r=0;r<4 && !joined;r++) {
                    int turn=turns[r];
                    city_shuffle(targets,spec.w,rng);
                    for(int t=0;t<spec.w;t++) {
                        int input=id+2+2*targets[t];
                        int4 joint=pools[input];
                        if(!village_matches(face,edge,source.high.w,joint.w,pools[input+1],turn)) continue;
                        int step=out.y-joint.y+city_steps[face].y;
                        int3 origin=to-city_turn(joint.xyz,turn);
                        int surface=0;
                        if(!rigid || !targetRigid) {
                            int2 p=from.xz-chunk*16+span/2;
                            if(any(p<0) || any(p>=span)) {
                                atomic_store_explicit(overflow,2u,memory_order_relaxed);
                                return;
                            }
                            surface=heights[i*span*span+p.y*span+p.x];
                            origin.y=surface-joint.y;
                        }
                        CityPiece child=city_piece(origin,spec,id,turn,space);
                        int expansion=pools[id+1].y;
                        if(expansion) child.high.y=max(child.high.y,child.low.y+expansion+1);
                        if(!fits_city(site.pieces,count,child,lo,hi)) continue;
                        if(count==city_capacity) {
                            atomic_store_explicit(overflow,1u,memory_order_relaxed);
                            return;
                        }
                        int delta=targetRigid?ground-step:1;
                        int y=rigid?from.y:targetRigid?origin.y+joint.y:surface+step/2;
                        child.from=int4(to.x,y-out.y+ground,to.z,parent);
                        child.to=int4(from.x,y-joint.y+delta,from.z,delta*256+depth+1);
                        site.pieces[count++]=child;
                        joined=true;
                        break;
                    }
                }
            }
        }
    }
    // Expanded collision boxes reserve room for children during placement.
    // The saved piece itself has the physical height of its template.
    for(int k=1;k<count;k++) {
        device CityPiece &p=site.pieces[k];
        p.high.y=p.low.y+pools[p.origin.w].y-1;
    }
    site.info.z=count;
}

kernel void village_slices(device const int2 *chunks,constant int4 &grid,device const int4 *pools,device const CityStart *villages,device CitySlice *slices,device atomic_uint *overflow,device CityPage *pages,uint i [[thread_position_in_grid]]) {
    int2 chunk=chunks[i],origin=chunk*16;
    int radius=pools[1].w,spacing=pools[0].x;
    int2 low=int2(floor_div(chunk.x-radius,spacing),floor_div(chunk.y-radius,spacing))-grid.xy;
    int2 high=int2(floor_div(chunk.x+radius,spacing),floor_div(chunk.y+radius,spacing))-grid.xy;
    device CitySlice &tile=slices[i];
    for(int pass=0;pass<2;pass++) {
        for(int z=low.y;z<=high.y;z++) for(int x=low.x;x<=high.x;x++) {
            device const CityStart &site=villages[z*grid.z+x];
            int n=site.info.z;
            if(!n || any(abs(site.info.xy-chunk)>radius)) continue;
            for(int k=0;k<n;k++) {
                device const CityPiece &p=site.pieces[k];
                int2 a=p.low.xz-origin,b=p.high.xz-origin;
                if(any(a>27) || any(b< -12)) continue;
                if(!pass) {
                    if(pools[p.origin.w+1].x) {
                        int base=p.low.y+(p.to.w>>8);
                        bool buried=pools[2+site.info.w].z<0;
                        tile.add(a,b,base,base,false,overflow,pages,true,buried);
                    }
                    continue;
                }
                if(k) tile.connector(p.to,origin,overflow,pages);
                for(int j=k+1;j<n;j++) {
                    int4 joint=site.pieces[j].from;
                    if(joint.w==k) tile.connector(joint,origin,overflow,pages);
                }
            }
        }
    }
}
