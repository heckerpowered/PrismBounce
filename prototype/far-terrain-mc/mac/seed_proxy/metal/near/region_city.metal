// Rigid jigsaw layout. Every row in the pool graph comes from resource
// metadata. No blocks, saved starts, biome samples or seed-specific boxes.
constant int city_capacity=384;
struct CityPiece {
    int4 low;     // min bound, free-space group
    int4 high;    // max bound, rotation
    int4 origin;  // template origin, resource row
    int4 from;    // junction in the parent, parent index
    int4 to;      // junction in this piece, depth
};
template<int Capacity>
struct RigidStart {
    int4 info;    // start chunk, count, common ground Y for rigid pieces
    CityPiece pieces[Capacity];
};
typedef RigidStart<city_capacity> CityStart;
inline int3 city_turn(int3 p,int rotation) {
    if(rotation&1) p=int3(-p.z,p.y,p.x);
    if(rotation&2) p.xz=-p.xz;
    return p;
}
inline int city_direction(int dir,int rotation) { return dir<4 ? (dir+rotation)&3 : dir; }
constant int3 city_steps[]={int3(1,0,0),int3(0,0,1),int3(-1,0,0),int3(0,0,-1),int3(0,1,0),int3(0,-1,0)};

template<typename Index>
inline void city_shuffle(thread Index *order,int n,thread LegacyStream &rng) {
    for(int k=0;k<n;k++) order[k]=k;
    for(int k=n;k>1;k--) {
        int r=rng.below(k);
        int a=order[k-1];
        order[k-1]=order[r];
        order[r]=a;
    }
}
inline CityPiece city_piece(int3 p,int4 spec,int row,int rotation,int space) {
    int3 opposite=p+city_turn(spec.xyz-1,rotation);
    return {int4(min(p,opposite),space),int4(max(p,opposite),rotation),int4(p,row),int4(0,0,0,-1),int4(0)};
}
inline bool fits_city(device const CityPiece *pieces,int count,thread const CityPiece &target,int3 lower,int3 upper) {
    if(any(target.low.xyz<lower) || any(target.high.xyz>upper)) return false;
    for(int i=0;i<count;i++) {
        if(pieces[i].low.w!=target.low.w) continue;
        if(all(target.low.xyz<=pieces[i].high.xyz) && all(target.high.xyz>=pieces[i].low.xyz)) return false;
    }
    return true;
}

kernel void city_sites(constant ulong &world,constant int4 &grid,device const int4 *pool,device const PerlinOctave *oct,device const StackLayer *layers,device const int *tree,device CityStart *cities,device atomic_uint *overflow,uint rowIndex [[thread_position_in_grid]],uint width [[threads_per_simdgroup]]) {
    if(rowIndex%width) return;
    uint i=rowIndex/width;
    int2 cell=grid.xy+int2(i%grid.z,i/grid.z);
    LegacyStream spread(world+ulong(long(cell.x))*341873128712ul+ulong(long(cell.y))*132897987541ul+ulong(pool[1].x));
    int cx=cell.x*24+spread.below(16);
    int cz=cell.y*24+spread.below(16);
    device CityStart &site=cities[i];
    site.info=int4(cx,cz,0,0);
    LegacyStream seed(world);
    ulong sx=seed.nextLong(),sz=seed.nextLong();
    LegacyStream rng(world^(ulong(long(cx))*sx)^(ulong(long(cz))*sz));
    int turn=rng.below(4);
    int root=pool[1].y;
    int row=pool[root+1+rng.below(pool[root].x)].x;
    int4 spec=pool[row];
    int sources[8],targets[8],order[48],turns[4];
    // The anchor lookup consumes a shuffle independently of expansion.
    city_shuffle(sources,spec.w,rng);
    int3 anchor=0;
    for(int k=0;k<spec.w;k++) {
        int link=row+1+sources[k]*2;
        if(pool[link+1].x==1) { anchor=city_turn(pool[link].xyz,turn); break; }
    }
    int4 config=pool[0];
    int3 start=int3(cx*16,config.x,cz*16)-anchor;
    CityPiece first=city_piece(start-int3(0,1,0),spec,row,turn,-1);
    int3 center=(first.low.xyz+first.high.xyz)/2;
    center.y=config.x;
    if(climate_at_quart(center>>2,oct,layers,tree)!=config.w) return;
    int3 lower=max(center-config.z,int3(INT_MIN,-64,INT_MIN));
    int3 upper=min(center+config.z,int3(INT_MAX,319,INT_MAX));
    int count=1;
    site.pieces[0]=first;
    for(int parent=0;parent<count;parent++) {
        CityPiece src=site.pieces[parent];
        if(src.to.w>=config.y) continue; // the static graph has empty fallback pools
        int n=pool[src.origin.w].w;
        city_shuffle(sources,n,rng);
        for(int k=0;k<n;k++) {
            int link=src.origin.w+1+2*sources[k];
            int4 edge=pool[link+1];
            if(!edge.z) continue;
            int face=city_direction(pool[link].w,src.high.w);
            int3 a=src.origin.xyz+city_turn(pool[link].xyz,src.high.w);
            int3 b=a+city_steps[face];
            bool inside=all(b>=src.low.xyz) && all(b<=src.high.xyz);
            int space=inside?parent:src.low.w;
            int3 lo=space<0?lower:site.pieces[space].low.xyz;
            int3 hi=space<0?upper:site.pieces[space].high.xyz;
            int choices=pool[edge.z].x;
            city_shuffle(order,choices,rng);
            bool joined=false;
            for(int q=0;q<choices && !joined;q++) {
                int id=pool[edge.z+1+order[q]].x;
                if(!id) break;
                city_shuffle(turns,4,rng);
                int4 shape=pool[id];
                for(int r=0;r<4 && !joined;r++) {
                    int rotation=turns[r];
                    city_shuffle(targets,shape.w,rng);
                    for(int t=0;t<shape.w;t++) {
                        int inlet=id+1+targets[t]*2;
                        int name=pool[inlet+1].x;
                        if(name && edge.y!=name) continue;
                        int front=city_direction(pool[inlet].w,rotation);
                        if(any(city_steps[front]!=-city_steps[face])) continue;
                        int3 origin=b-city_turn(pool[inlet].xyz,rotation);
                        CityPiece child=city_piece(origin,shape,id,rotation,space);
                        if(!fits_city(site.pieces,count,child,lo,hi)) continue;
                        if(count>=city_capacity) {
                            atomic_store_explicit(overflow,1u,memory_order_relaxed);
                            return;
                        }
                        child.from=int4(b.x,start.y,b.z,parent);
                        child.to=int4(a.x,start.y-city_steps[face].y,a.z,src.to.w+1);
                        site.pieces[count++]=child;
                        joined=true;
                        break;
                    }
                }
            }
        }
    }
    site.info=int4(cx,cz,count,start.y);
}

// Store only the adaptation terms reaching each terrain tile. Coordinates
// are relative to the tile corner so the footprint is distance independent.
struct CityPage {
    short4 bounds[32];
    short2 levels[32];
};
struct CitySlice {
    int4 range; // total, first Y, last Y, rigid count
    uint page[32];

    // A tile has one writer. Boxes grow from the beginning and junctions
    // from the end so density always sums boxes first, across structures.
    void add(int2 low,int2 high,int base,int top,bool junction,device atomic_uint *budget,device CityPage *pages,bool thin=false,bool buried=false,bool enclosed=false) device {
        int n=range.x;
        if(n==1024) {
            atomic_store_explicit(budget,1u,memory_order_relaxed);
            return;
        }
        int group=junction?n-range.w:range.w;
        int slot=junction?1023-group:group;
        if(!(group&31) && n<=1024-32) {
            uint index=atomic_fetch_add_explicit(budget+1,1u,memory_order_relaxed);
            if(index>=atomic_load_explicit(budget+2,memory_order_relaxed)) {
                atomic_store_explicit(budget,1u,memory_order_relaxed);
                return;
            }
            page[slot>>5]=index;
        }
        device CityPage &out=pages[page[slot>>5]];
        out.bounds[slot&31]=short4(short2(low),short2(high));
        // Below the world floor, -65, -66 and -67 identify thin, junction
        // and bury. Encapsulated boxes also retain their actual upper Y.
        out.levels[slot&31]=short2(base,junction?-66:buried?-67:thin?-65:enclosed?-512-top:top);
        range=int4(n+1,min(range.y,base-12),max(range.z,top+11),range.w+int(!junction));
    }
    void connector(int4 point,int2 origin,device atomic_uint *budget,device CityPage *pages) device {
        int2 rel=point.xz-origin;
        if(all(rel> -12) && all(rel<27)) add(rel,rel,point.y,point.y,true,budget,pages);
    }
    float density(int2 local,int y,device const CityPage *pages) const device {
        if(y<range.y || y>range.z) return 0.f;
        float sum=0;
        for(int k=0;k<range.x;k++) {
            int slot=k<range.w?k:1023-(k-range.w);
            device const CityPage &in=pages[page[slot>>5]];
            int2 h=int2(in.levels[slot&31]);
            int4 box=int4(in.bounds[slot&31]);
            bool rigid=h.y!=-66;
            int2 d=rigid ? max(0,max(box.xy-local,local-box.zw)) : local-box.xy;
            int ground=y-h.x;
            bool enclosed=h.y< -67;
            int top=enclosed?-512-h.y:h.y;
            int dy=top>=-64?max(0,max(-ground,y-top)):ground;
            if(dy< -12 || dy>=12 || any(d< -12) || any(d>=12)) continue;
            float horizontal=float(d.x*d.x+d.y*d.y);
            // BURY in Beardifier uses a six-block radius and half the
            // vertical distance. Its junctions still use the beard kernel.
            if(enclosed) {
                float d2=horizontal+float(dy*dy);
                if(d2<144.f) sum+=.8f*(1.f-sqrt(d2)/12.f);
                continue;
            }
            if(h.y==-67) {
                float d2=horizontal+.25f*float(ground*ground);
                if(d2<36.f) sum+=1.f-sqrt(d2)/6.f;
                continue;
            }
            float v=float(ground)+.5f;
            float halfSq=(horizontal+v*v)*.5f;
            float inv=as_type<float>(0x5f3759dfu-(as_type<uint>(halfSq)>>1));
            inv*=1.5f-.5f*halfSq*inv*inv;
            float offset=float(dy)+.5f;
            float weight=exp(-(horizontal+offset*offset)/16.f);
            sum+=(-v*.5f*inv)*weight*(rigid?.8f:.4f);
        }
        return sum;
    }
};
template<int Capacity>
inline uint rigid_slices(int2 chunk,int4 grid,device const RigidStart<Capacity> *sites,device CitySlice &tile,device atomic_uint *overflow,device CityPage *pages,int spacing,bool enclosed) {
    int bottom=320,top=-65;
    int2 origin=chunk*16;
    int2 lower=int2(floor_div(chunk.x-10,spacing),floor_div(chunk.y-10,spacing))-grid.xy;
    int2 upper=int2(floor_div(chunk.x+10,spacing),floor_div(chunk.y+10,spacing))-grid.xy;
    for(int pass=0;pass<2;pass++) {
        for(int z=lower.y;z<=upper.y;z++) for(int x=lower.x;x<=upper.x;x++) {
            device const RigidStart<Capacity> &site=sites[grid.z*z+x];
            int count=site.info.z;
            if(!count || any(abs(site.info.xy-chunk)>10)) continue;
            for(int k=0;k<count;k++) {
                device const CityPiece &p=site.pieces[k];
                int2 lo=p.low.xz-origin,hi=p.high.xz-origin;
                if(any(lo>27) || any(hi< -12)) continue;
                if(!pass) {
                    if(all(lo<=15) && all(hi>=0)) {
                        bottom=min(bottom,p.low.y);
                        top=max(top,p.high.y);
                    }
                    tile.add(lo,hi,enclosed?p.low.y:site.info.w,p.high.y,false,overflow,pages,false,false,enclosed);
                    continue;
                }
                // Order is per piece: first the incoming junction, then
                // outgoing junctions in placement order.
                if(k) tile.connector(p.to,origin,overflow,pages);
                for(int j=k+1;j<count;j++) {
                    int4 link=site.pieces[j].from;
                    if(link.w==k) tile.connector(link,origin,overflow,pages);
                }
            }
        }
        if(top<bottom && !tile.range.x) break;
    }
    return uint(max(0,top-bottom+1));
}

kernel void city_slices(device const int2 *chunks,constant int4 &grid,device const CityStart *cities,device CitySlice *slices,device atomic_uint *overflow,device CityPage *pages,uint i [[thread_position_in_grid]]) {
    slices[i].range=int4(0,320,-65,0);
    rigid_slices(chunks[i],grid,cities,slices[i],overflow,pages,24,false);
}
