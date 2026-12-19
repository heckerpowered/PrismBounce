// The sparse solver samples a 4 x 8 x 4 lattice. Adjacent columns,
// including sites on opposite sides of a cell, often need the same
// corner. The table holds an index into immutable coordinates, and
// equality always compares both untruncated signed coordinates.
inline int2 horizon_corner(device const int2 *xz,uint k) {
    return (xz[k/4]&~3)+int2((k>>1)&1,k&1)*4;
}
inline uint horizon_support(int2 p,uint k) {
    return k & ~(uint((p.x&3)==0)*2u+uint((p.y&3)==0));
}
kernel void horizon_intern(device const int2 *xz,device atomic_uint *table,constant uint &mask,device uint *owners,uint k [[thread_position_in_grid]]) {
    if(horizon_support(xz[k/4],k)!=k) { owners[k]=0;return; }
    int2 p=horizon_corner(xz,k);
    uint hash=uint(p.x/4)*0x8da6b343u ^ uint(p.y/4)*0xd8163841u;
    uint slot=(hash^(hash>>16))&mask;
    for(;;) {
        uint old=UINT_MAX;
        if(atomic_compare_exchange_weak_explicit(table+slot,&old,k,memory_order_relaxed,memory_order_relaxed)) {
            owners[k]=k;
            return;
        }
        if(old==UINT_MAX) continue;
        if(all(horizon_corner(xz,old)==p)) { owners[k]=old;return; }
        slot=(slot+1)&mask;
    }
}

// Upper bound for node 62 in the exported Overworld router. The smoothed
// blend is a convex combination of two signed sums. Evaluate only their
// four largest terms. A smeared Perlin gradient has two nonzero components
// of magnitude one and local offsets at most one. The extra slack covers
// float interpolation, the 1e-7 Y rounding term, and layer accumulation.
// Derive the omitted weight from the two limit stacks independently of
// their order or scale. Use the full node if an unfamiliar range appears.
kernel void horizon_weights(device const StackLayer *layers,device float2 *slack) {
    float2 limit=0;
    for(int i=0;i<2;i++) {
        StackRef2 ref=i?blends[0].max_limit:blends[0].min_limit;
        if(ref.count<4 || ref.count>32) { *slack=INFINITY;return; }
        float sum=0;
        for(int k=0;k<ref.count;k++) {
            sum+=abs(layers[ref.first+k].amplitude);
            if(k<ref.count-4) limit[i]=sum;
        }
        if(!(sum<=1.001f)) { *slack=INFINITY;return; }
    }
    *slack=2.18f*limit+.005f;
}
inline bool ridge_possible(thread const RouterTables &t,int2 p,int y,float trend,float2 error) {
    if(!(trend>=-996.f && trend<-.005f)) return true;
    if(trend< -2.2f) return false;
    const Wide xs(0x1.5634bcp+7f,0x1.a9fbe8p-19f),ys(0x1.5634bcp+6f,0x1.a9fbe8p-20f);
    for(uint i=0;i<2;i++) {
        StackRef2 ref=i?blends[0].max_limit:blends[0].min_limit;
        float tail=stack_add_volume(0.f,t.layers+ref.first+ref.count-4,4,t.octaves,true,p.x,y,p.y,xs,ys,1.f);
        if(!(trend+tail< -error[i])) return true;
    }
    return false;
}

// Use one entry per distinct active 4x4 lattice corner in this slab.
// Store the references by uncompressed site, since the second angular
// pass only retains sites belonging to potentially visible facets.
kernel void horizon_sources(device const int2 *xz,device const uint *ids,device const short *cuts,device const uint *owners,device uint *indices,device atomic_uint *bottom,device uint *jobs,device atomic_uint *count,uint k [[thread_position_in_grid]]) {
    uint i=k/4;
    uint corner=horizon_support(xz[i],k);
    uint owner=owners[corner];
    indices[4*ids[i]+(k&3)]=owner;
    if(corner!=k) return;
    atomic_fetch_min_explicit(bottom+owner,uint(int(cuts[i])+64),memory_order_relaxed);
    if(owner==k) jobs[atomic_fetch_add_explicit(count,1u,memory_order_relaxed)]=k;
}

// Below -40 a positive slide can restore density. At and above 256 the
// top slide is strictly negative. Between those levels node 188 is bounded
// above by node 62 whenever the latter is in [-1000,0). Eight negative
// corners bound the whole interpolated density cell, including cave cuts.
kernel void horizon_ceiling(device const int2 *xz,device const PerlinOctave *oct,device const StackLayer *layers,device const uint *bottom,device short *ceilings,constant float2 &error,device const uint *jobs,device const uint *count,device float4 *cache,uint index [[thread_position_in_grid]]) {
    if(index>=*count) return;
    uint k=jobs[index];
    int cut=int(bottom[k])-64,upper=max(-33,cut-1);
    int2 p=horizon_corner(xz,k);
    RouterTables t{oct,layers};
    ColumnA c{t,p.x,0,p.y};
    float terms[4]={c.n36(),c.n47(),c.n54(),0.f};
    VolY0Eval b{t,p.x,0,p.y};
    b.m36=terms[0]; b.h36=true;
    b.m54=terms[2]; b.h54=true;
    int water=clamp(int(floor(b.n251()/8.f))*8,63,248)+6;
    cache[k]=float4(terms[0],terms[1],terms[2],float(water));
    if(cut<=255) {
        for(int y=248;y>=max(-40,cut&~7);y-=8) {
            CornerEval e{t,p.x,y,p.y,terms};
            if(any(!isfinite(error)) || ridge_possible(t,p,y,e.n59(),error)) { upper=max(upper,y+7);break; }
        }
    }
    ceilings[k]=short(min(255,upper));
}

// The inexpensive fourth term is needed only for surviving sites.
kernel void horizon_columns(device const int2 *xz,device const PerlinOctave *oct,device const StackLayer *layers,device float4 *columns,device const uint *ids,constant uint &first,device const uint *indices,device const float4 *cache,uint k [[thread_position_in_grid]]) {
    if(horizon_support(xz[k/4],k)!=k) return;
    int2 p=horizon_corner(xz,k);
    RouterTables t{oct,layers};
    ColumnA c{t,p.x,0,p.y};
    uint key=4*ids[first+k/4]+(k&3);
    columns[k]=float4(cache[indices[key]].xyz,c.n160());
}

// Every XZ with the same aquifer origin uses the same nine upper
// samples. The table stores an index into immutable coordinates. Hash
// collisions compare the full signed origin, never just a truncated key.
kernel void horizon_aquifers(device const int2 *xz,device atomic_uint *table,constant uint &mask,device uint *owners,uint i [[thread_position_in_grid]]) {
    int2 p=aq_origin(xz[i]);
    uint hash=uint(p.x)*0x8da6b343u ^ uint(p.y)*0xd8163841u;
    uint slot=(hash^(hash>>16))&mask;
    for(;;slot=(slot+1)&mask) {
        uint old=UINT_MAX;
        if(atomic_compare_exchange_weak_explicit(table+slot,&old,i,memory_order_relaxed,memory_order_relaxed)) {
            owners[i]=i;
            return;
        }
        if(old!=UINT_MAX && all(aq_origin(xz[old])==p)) {
            owners[i]=old;
            return;
        }
    }
}

inline int2 horizon_water_site(device const int2 *xz,uint i) {
    return 16*aq_origin(xz[i/9])+int2(i%3,(i%9)/3)*4;
}

// Every owner needs a 3x3 grid of preliminary surface limits. An exact
// lattice match already has the two horizontal router terms in registers
// or in the per-slab table. Compact only missing work for the GPU.
kernel void horizon_water_tasks(device const int2 *xz,device const uint *owners,device const uint *table,constant uint &mask,device const float4 *cache,device short *levels,device uint *jobs,device atomic_uint *count,uint i [[thread_position_in_grid]]) {
    if(owners[i/9]!=i/9) return;
    int2 p=horizon_water_site(xz,i);
    uint hash=uint(p.x/4)*0x8da6b343u ^ uint(p.y/4)*0xd8163841u;
    uint slot=(hash^(hash>>16))&mask;
    for(;;slot=(slot+1)&mask) {
        uint k=table[slot];
        if(k==UINT_MAX) break;
        if(all(horizon_corner(xz,k)==p)) {
            levels[i]=short(cache[k].w);
            return;
        }
    }
    jobs[atomic_fetch_add_explicit(count,1u,memory_order_relaxed)]=i;
}

kernel void horizon_water(device const int2 *xz,device const PerlinOctave *oct,device const StackLayer *layers,device short *levels,device const uint *jobs,device const uint *count,uint index [[thread_position_in_grid]]) {
    if(index>=*count) return;
    uint i=jobs[index];
    int2 p=horizon_water_site(xz,i);
    RouterTables t{oct,layers};
    // fts_find starts at n251 rounded down to a multiple of eight.
    // The upper slide is already negative at 256. Pressure is negative
    // six blocks above both levels, just as in fluid_ceiling.
    VolY0Eval b{t,p.x,0,p.y};
    levels[i]=short(clamp(int(floor(b.n251()/8.f))*8,63,248)+6);
}

// Common ceiling for the interpolated body and for pressure from the four
// nearby aquifer cells. Keep the same broad-phase test as the dense solver.
kernel void horizon_bounds(device const uint *ids,device const short *solid,device const short *fluid,device short *top,device short2 *bounds,device const uint *owners,constant uint &sparse,device const uint *indices,device const short *cuts,uint i [[thread_position_in_grid]]) {
    int body=sparse?min(int(cuts[i])-1,255):-65,water=69;
    for(uint j=0;j<4;j++) body=max(body,int(solid[sparse?indices[ids[i]*4+j]:i*4+j]));
    uint owner=sparse?owners[i]:i;
    for(uint j=0;j<9;j++) water=max(water,int(fluid[owner*9+j]));
    bounds[ids[i]]=short2(body,water);
    top[ids[i]]=short(max(body,water)+13);
}

// Evaluate just the first window under the proven height ceiling. A missed
// solid is an unresolved request, never an empty column or a low surrogate.
constant uint first_bands=4;
constant uint extra_bands=10;

// Indirect arguments, in 32-bit words, are shared with horizon.h.
// Counts precede each set of (groupsX,groupsY,groupsZ) records.
constant uint grid_count=16;
constant uint extra_count=20;
constant uint unique_grid_count=35;
constant uint pressure_count=39;
kernel void horizon_extra_size(device uint *args) {
    uint n=args[extra_count];
    args[21]=(n*4+31)/32;args[22]=extra_bands;args[23]=1;
    args[24]=(n+31)/32;args[25]=1;args[26]=1;
}
// There are 26 possible Y coordinates, 256 down to 56 in steps of
// eight. A single mask survives the second window. Keep 49 slots per
// column so the dense fallback can reuse the allocation afterwards.
constant uint first_knot_count=27;
constant uint extra_knot_count=31;
kernel void horizon_request(device const int2 *xz,device const uint *owners,device atomic_uint *seen,device uint *jobs,device const uint *ids,constant uint &start,device const short2 *bounds,device const uint *extra,device atomic_uint *args,constant uint &extend,uint2 id [[thread_position_in_grid]]) {
    uint i=id.x/4;
    if(extend) {
        if(i>=atomic_load_explicit(args+extra_count,memory_order_relaxed)) return;
        i=extra[i];
        id.x=4*i+(id.x&3);
        id.y+=first_bands+1;
    }
    if(horizon_support(xz[i],id.x)!=id.x) return;
    int top=(max(int(bounds[ids[start+i]].x),68)&~7)+8;
    int y=top-int(id.y)*8;
    if(y<56) return;
    uint owner=owners[id.x],level=uint(256-y)/8;
    uint bit=1u<<level;
    if(atomic_fetch_or_explicit(seen+owner,bit,memory_order_relaxed)&bit) return;
    uint index=atomic_fetch_add_explicit(args+(extend?extra_knot_count:first_knot_count),1u,memory_order_relaxed);
    jobs[index]=owner*32+level;
}
kernel void horizon_work_size(device uint *args,constant uint &k) {
    args[k+1]=(args[k]+31)/32;args[k+2]=1;args[k+3]=1;
}
kernel void horizon_knots(device const int2 *xz,device const PerlinOctave *oct,device const StackLayer *layers,device const float4 *columns,device float *knots,device const uint *jobs,device const uint *args,constant uint &extend,uint k [[thread_position_in_grid]]) {
    if(k>=args[extend?extra_knot_count:first_knot_count]) return;
    uint job=jobs[k],owner=job/32,level=job&31;
    int2 p=horizon_corner(xz,owner);
    int y=256-int(level)*8;
    float4 c=columns[owner];
    float terms[4]={c.x,c.y,c.z,c.w};
    RouterTables t{oct,layers};
    CornerEval e{t,p.x,y,p.y,terms};
    device float *out=knots+(owner*49+level)*5;
    out[0]=e.n193();out[1]=e.n198();out[2]=e.n206();out[3]=e.n209();out[4]=e.n213();
}

#ifdef REGION_LATTICE
// Sparse columns are not a contiguous domain. Generate the two X and
// two Z entries per sample and the same 26 Y entries per batch.
kernel void horizon_axes(device const PerlinOctave *oct,device const StackLayer *layers,device LatticeAxis *axes,device const LatticePlan *plan,device const int2 *xz,constant uint &count,uint2 id [[thread_position_in_grid]]) {
    LatticePlan request=plan[id.y];
    device const StackLayer &entry=layers[request.layer];
    device const PerlinOctave &o=oct[entry.octave];
    uint k=id.x;
    bool y=k>=count;
    int block;
    if(y) block=256-int(k-count)*8;
    else {
        int p=xz[k/4][(k>>1)&1];
        if((k&1) && (p&3)==0) return;
        block=(p&~3)+int(k&1)*4;
    }
    Wide offset=y?o.oy:(k&2?o.oz:o.ox);
    axes[id.y*(count+26)+k]=lattice_axis(o,request,offset,entry.frequency,block,y);
}
kernel void horizon_lattice_knots(device const int2 *xz,device const PerlinOctave *oct,device const StackLayer *layers,device const float4 *columns,device float *knots,device const uint *jobs,device const uint *args,device const LatticeAxis *axes,constant uint &count,constant uint &extend,uint k [[thread_position_in_grid]]) {
    if(k>=args[extend?extra_knot_count:first_knot_count]) return;
    uint job=jobs[k],owner=job/32,level=job&31;
    int2 p=horizon_corner(xz,owner);
    int y=256-int(level)*8;
    float4 c=columns[owner];
    float terms[4]={c.x,c.y,c.z,c.w};
    RouterTables t{oct,layers};
    uint first=owner&~3u;
    int3 site=int3(first+((owner>>1)&1),count+level,first+2+(owner&1));
    LatticeSample sample{axes,site,int(count+26)};
    LatticeCorner e{t,p.x,y,p.y,terms,sample};
    device float *out=knots+(owner*49+level)*5;
    out[0]=e.n193();out[1]=e.n198();out[2]=e.n206();out[3]=e.n209();out[4]=e.n213();
}

#endif

inline uint4 horizon_offsets(device const uint4 *owners,uint i,int2 p) {
    uint4 indices=owners[i];
    // Zero interpolation weights need no second sample. Alias the
    // corresponding address, keeping the order of the other lerps.
    if((p.x&3)==0) indices=indices.xyxy;
    if((p.y&3)==0) indices=indices.xxzz;
    return indices*245;
}
inline float horizon_level(device const float *s,uint4 offsets,float dx,float dz) {
    float l=mth_lerp(dz,s[offsets.x],s[offsets.y]);
    float r=mth_lerp(dz,s[offsets.z],s[offsets.w]);
    return mth_lerp(dx,l,r);
}
inline int horizon_solid(device const float *knots,uint4 offsets,int2 p,int top,uint begin,uint end) {
    float dx=(p.x&3)*.25f,dz=(p.y&3)*.25f;
    float upper[5],lower[5];
    for(int k=0;k<5;k++) upper[k]=horizon_level(knots+begin*5+k,offsets,dx,dz);
    for(uint band=begin+1;band<=end;band++) {
        int y=top-int(band)*8;
        if(y<56) break;
        for(int k=0;k<5;k++) lower[k]=horizon_level(knots+band*5+k,offsets,dx,dz);
        if(max(upper[0],lower[0])>=-1.e-5f) {
            float v[5],delta[5];
            for(int k=0;k<5;k++) {
                v[k]=lower[k];
                delta[k]=(upper[k]-v[k])*.125f;
            }
            int hit=-1;
            for(int j=0;j<8;j++) {
                float cave=(v[1]>=-1000000.f && v[1]<0.f)?64.f:v[2]+1.5f*max(abs(v[3]),abs(v[4]));
                if(min(un_squeeze(v[0]),cave)>0.f) hit=j;
                for(int k=0;k<5;k++) v[k]+=delta[k];
            }
            if(hit>=0) return y+hit;
        }
        for(int k=0;k<5;k++) upper[k]=lower[k];
    }
    return -65;
}

// A surface above sea level can be raised only by fluid or positive
// barrier pressure. At y >= max(levels)+6 both states are dry and the
// pressure gradient is <= -2.6, outside the noise branch. For levels
// above 63 the center cannot be flooded, so f == 0 in status_for().
// Test the corresponding floodedness interval before building any grids.
inline bool may_raise(thread const RouterTables &t,ulong world,int2 p,int solid,int upper) {
    if(solid<68) return true;
    if(solid+1>=upper) return false;
    int2 base=aq_origin(p);
    for(int gy=(solid+2)/12-1;gy<=(upper+1)/12+1;gy++) {
        for(int j=0;j<4;j++) {
            int3 g=int3(base.x+(j&1),gy,base.y+(j>>1));
            Rng r=fluid_rng(world,g);
            int x=g.x*16+r.bounded(10);
            int y=g.y*12+r.bounded(9);
            int z=g.z*16+r.bounded(10);
            float n=clamp(eval_point(t,x,y,z,1),-1.f,1.f);
            if(n<=-.8f+1.2f || n>-.3f+1.1f) continue;
            if(eval_point(t,x,y,z,4)>0.f) continue;
            int cy=floor_div(y,40);
            float spread=eval_point(t,x>>4,cy,z>>4,2)*10.f;
            if(cy*40+20+int(floor(spread/3.f))*3>solid-5) return true;
        }
    }
    return false;
}
// Y=59..68 has one common aquifer neighborhood. Only the nearest
// position, and the next two when similarity is positive, can change
// resolve_fluid. Mark exactly the union needed by this vertical interval.
inline uint water_neighbors(int2 p,int first,thread const int3 *cells) {
    uint mask=0;
    for(int y=first;y<=68;y++) {
        int3 ds=int3(INT_MAX);
        uint3 order=0;
        for(uint c=0;c<12;c++) {
            int3 q=cells[c]-int3(p.x,y,p.y);
            int d=q.x*q.x+q.y*q.y+q.z*q.z;
            uint bit=1u<<c;
            if(d<=ds.x) { ds=int3(d,ds.xy);order=uint3(bit,order.xy); }
            else if(d<=ds.y) { ds.yz=int2(d,ds.y);order.yz=uint2(bit,order.y); }
            else if(d<=ds.z) { ds.z=d;order.z=bit; }
        }
        mask|=order.x;
        if(ds.y-ds.x<25) mask|=order.y;
        // The b,c pressure can be positive even if a,c are too far apart.
        if(ds.y-ds.x<25 && ds.z-ds.y<25) mask|=order.z;
    }
    return mask;
}

// Store the 13 offsets from nearby[] as bits on a 6-by-4 grid for each
// possible jitter quart. Overlapping stencils then evaluate a height once.
inline void request_water(int2 p,int first,ulong world,uint i,device int4 *cells,device uint *queue,device atomic_uint *tail) {
    int2 base=aq_origin(p);
    int3 sites[12];
    for(int k=0;k<12;k++) {
        int3 g=int3(base.x+(k/6),4+(k%6)/2,base.y+(k&1));
        Rng r=fluid_rng(world,g);
        int x=r.bounded(10),y=r.bounded(9),z=r.bounded(10);
        sites[k]=g*int3(16,12,16)+int3(x,y,z);
    }
    uint selected=water_neighbors(p,first,sites);
    uint stencils[9]={};
    uint support=0;
    for(int k=0;k<13;k++) support|=1u<<uint(nearby[k].x+3+6*(nearby[k].y+1));
    for(int k=0;k<12;k++) {
        bool needed=(selected>>k)&1;
        int index=(k/6)+2*(k&1)+4*((k%6)/2);
        cells[i*AQ_N+44+index]=int4(sites[k],needed?INT_MIN:253);
        if(needed) {
            int2 q=(sites[k].xz>>2)-4*base;
            uint jitter=(q.y&3)*3+(q.x&3);
            stencils[jitter]|=support<<((q.x>>2)+6*(q.y>>2));
        }
    }
    uint n=0;
    for(uint k=0;k<9;k++) n+=popcount(stencils[k]);
    uint out=atomic_fetch_add_explicit(tail,n,memory_order_relaxed);
    for(uint k=0;k<9;k++) {
        for(uint mask=stencils[k];mask;mask&=mask-1) {
            uint bit=ctz(mask),x=(bit%6)*4+k%3,z=(bit/6)*4+k/3;
            queue[out++]=i*GRID_N+z*GRID_W+x;
        }
    }
}

kernel void horizon_probe(device const int2 *xz,device const PerlinOctave *oct,device const StackLayer *layers,device const float *knots,device const uint *ids,constant uint &start,device const short2 *bounds,constant ulong &world,device int2 *wet,device uint *retry,device atomic_uint *count,device int4 *cells,device uint *queue,device uint *extra,device const uint4 *owners,device int2 *high,constant uint &extend,uint i [[thread_position_in_grid]]) {
    if(extend) {
        if(i>=atomic_load_explicit(count+extra_count,memory_order_relaxed)) return;
        i=extra[i];
    }
    int2 ceiling=int2(bounds[ids[start+i]]);
    int2 p=xz[i];
    int top=(max(ceiling.x,68)&~7)+8;
    uint begin=extend?first_bands:0, end=extend?first_bands+extra_bands:first_bands;
    int solid=horizon_solid(knots+5*((256-top)/8),horizon_offsets(owners,i,p),p,top,begin,end);
    if(!extend && solid==-65 && top-int(end)*8>56) {
        extra[atomic_fetch_add_explicit(count+extra_count,1u,memory_order_relaxed)]=i;
        return;
    }
    RouterTables t{oct,layers};
    if(solid>=68) {
        if(solid+1>=ceiling.y) wet[i]=int2(solid,0);
        else {
            high[atomic_fetch_add_explicit(count+pressure_count,1u,memory_order_relaxed)]=int2(i,solid);
            wet[i]=int2(solid,-3);
        }
        return;
    }
    if(!may_raise(t,world,p,68,ceiling.y)) {
        if(top-int(end)*8<=max(59,solid+1)) {
            wet[i]=int2(solid,-1);
            request_water(p,max(59,solid+1),world,i,cells,queue,count+grid_count);
            return;
        }
    }
    wet[i]=int2(-65,-2);
    retry[atomic_fetch_add_explicit(count,1u,memory_order_relaxed)]=i;
}

// The highest possible block above a dry surface has to come from
// a fluid cell or a positive pressure between two cells. At y>=L+5
// both cells with levels <=L are dry and the gradient is <=-2.2,
// outside the barrier-noise branch. Therefore at least one fluid level
// must reach solid+1-4. Above sea level that requires *every* value
// of the 13-point minimum in status_for to be high enough.
inline bool high_aquifer(thread const RouterTables &t,ulong world,int3 g,int2 base,int lowest) {
    Rng draw=fluid_rng(world,g);
    int x=g.x*16+draw.bounded(10);
    int y=g.y*12+draw.bounded(9);
    int z=g.z*16+draw.bounded(10);
    float n=clamp(eval_point(t,x,y,z,1),-1.f,1.f);
    if(n<=-.8f+1.2f || n>-.3f+1.1f) return false;
    int cy=floor_div(y,40);
    float spread=eval_point(t,x>>4,cy,z>>4,2)*10.f;
    if(cy*40+20+int(floor(spread/3.f))*3<lowest || eval_point(t,x,y,z,4)>0.f) return false;
    int2 center=int2(x,z)>>2;
    for(int j=0;j<13;j++) {
        int2 q=center+4*nearby[j],rel=q-base*4;
        int level=(all(rel>=0)&&all(rel<=6))?fts_volume(t,q.x*4,q.y*4):fts_point(t,q.x*4,q.y*4);
        if(level<lowest || (!j && y-12>level+8)) return false;
    }
    return true;
}

kernel void pressure_size(device uint *args) {
    args[40]=args[pressure_count];
    args[41]=1;
    args[42]=1;
}
kernel void horizon_pressure(device const int2 *xz,device const PerlinOctave *oct,device const StackLayer *layers,device const uint *ids,constant uint &start,device const short2 *bounds,constant ulong &world,device const int2 *high,device int2 *wet,device uint *retry,device atomic_uint *count,uint job [[threadgroup_position_in_grid]],uint lane [[thread_index_in_simdgroup]],uint width [[threads_per_simdgroup]]) {
    uint i=high[job].x;
    int solid=high[job].y,upper=bounds[ids[start+i]].y;
    int2 base=aq_origin(xz[i]);
    int low=(solid+2)/12-1,hi=(upper+1)/12+1;
    RouterTables t{oct,layers};
    bool pending=false;
    for(uint k=lane;k<uint(4*(hi-low+1));k+=width) {
        int3 g=int3(base.x+int(k&1),low+int(k>>2),base.y+int((k>>1)&1));
        if(high_aquifer(t,world,g,base,solid-3)) { pending=true;break; }
    }
    bool anyCandidate=simd_any(pending);
    if(lane) return;
    if(anyCandidate) retry[atomic_fetch_add_explicit(count,1u,memory_order_relaxed)]=i;
    else wet[i]=int2(solid,0);
}

// Point and volume evaluate different preliminary levels. Only share a
// result when the coordinates AND the evaluator agree. A hash conflict
// keeps the original job, imposing no probing or capacity requirement.
inline int3 horizon_grid_site(device const int2 *xz,uint key) {
    uint pos=key%GRID_N;
    int2 q=int2(pos%GRID_W,pos/GRID_W)-int2(12,4);
    return int3(4*aq_origin(xz[key/GRID_N])+q,int(all(q>=0)&&all(q<=6)));
}
kernel void horizon_grid_intern(device const int2 *xz,device const uint *queue,device atomic_uint *args,device atomic_uint *table,constant uint &mask,device uint *owners,device uint *jobs,uint i [[thread_position_in_grid]]) {
    if(i>=atomic_load_explicit(args+grid_count,memory_order_relaxed)) return;
    uint key=queue[i];
    int3 p=horizon_grid_site(xz,key);
    uint hash=uint(p.x)*0x8da6b343u ^ uint(p.y)*0xd8163841u ^ uint(p.z)*0xcb1ab31fu;
    uint slot=(hash^(hash>>16))&mask;
    uint old=UINT_MAX;
    if(!atomic_compare_exchange_weak_explicit(table+slot,&old,key,memory_order_relaxed,memory_order_relaxed)
        && old!=UINT_MAX && all(horizon_grid_site(xz,old)==p)) {
        owners[i]=old;
        return;
    }
    owners[i]=key;
    jobs[atomic_fetch_add_explicit(args+unique_grid_count,1u,memory_order_relaxed)]=key;
}
kernel void horizon_grid(device const int2 *xz,device const PerlinOctave *oct,device const StackLayer *layers,device const uint *jobs,device const uint *args,device short *out,uint i [[thread_position_in_grid]]) {
    if(i>=args[unique_grid_count]) return;
    uint key=jobs[i];
    int3 p=horizon_grid_site(xz,key);
    RouterTables t{oct,layers};
    out[key]=short(p.z?fts_volume(t,p.x*4,p.y*4):fts_point(t,p.x*4,p.y*4));
}
kernel void horizon_grid_scatter(device const uint *queue,device const uint *args,device const uint *owners,device short *out,uint i [[thread_position_in_grid]]) {
    if(i>=args[grid_count]) return;
    if(queue[i]!=owners[i]) out[queue[i]]=out[owners[i]];
}

kernel void horizon_cells(device const int2 *xz,device const PerlinOctave *oct,device const StackLayer *layers,device const short *grid,device int4 *cells,device const int2 *wet,uint id [[thread_position_in_grid]]) {
    uint i=id/12;
    if(wet[i].y!=-1) return;
    device int4 &cell=cells[i*AQ_N+44+id%12];
    if(cell.w!=INT_MIN) return;
    RouterTables t{oct,layers};
    int2 status=status_for(t,grid+i*GRID_N,aq_origin(xz[i])*4,cell.xyz);
    cell.w=status.x*4+status.y;
}

kernel void horizon_sea(device const int2 *xz,device const PerlinOctave *oct,device const StackLayer *layers,device const float *knots,device const int4 *cells,device int2 *wet,device uint *retry,device atomic_uint *count,device const uint4 *owners,uint i [[thread_position_in_grid]]) {
    if(wet[i].y!=-1) return;
    int solid=wet[i].x;
    uint4 offsets=horizon_offsets(owners,i,xz[i]);
    int2 p=xz[i];
    float dx=(p.x&3)*.25f,dz=(p.y&3)*.25f;
    RouterTables t{oct,layers};
    for(int y0=64;y0>=56 && y0+7>solid;y0-=8) {
        device const float *lower=knots+5*((256-y0)/8);
        float v[5],step[5],density[8];
        for(int k=0;k<5;k++) {
            v[k]=horizon_level(lower+k,offsets,dx,dz);
            step[k]=(horizon_level(lower-5+k,offsets,dx,dz)-v[k])*.125f;
        }
        for(int j=0;j<8;j++) {
            density[j]=min(un_squeeze(v[0]),v[1]>=-1000000.f && v[1]<0.f ? 64.f:v[2]+1.5f*max(abs(v[3]),abs(v[4])));
            for(int k=0;k<5;k++) v[k]+=step[k];
        }
        for(int y=min(y0+7,68);y>=max(y0,max(59,solid+1));y--) {
            // If the grid peak would skip this Y, every one of the twelve
            // centers lies above its preliminary level and yields global water.
            int mat=resolve_fluid(t,cells+i*AQ_N,int3(p.x,y,p.y),density[y-y0],319);
            if(mat) { wet[i]=int2(y,int(y<63 && mat!=3));return; }
        }
    }
    if(solid>=58) wet[i]=int2(solid,0);
    else retry[atomic_fetch_add_explicit(count,1u,memory_order_relaxed)]=i;
}

// Indirect dispatch keeps the unresolved set on the device. Every extra
// lane in the padded group uses the first valid request, and is not stored.
kernel void horizon_queue(device const int2 *xz,device int2 *batch,device const uint *retry,device uint *args,uint i [[thread_position_in_grid]]) {
    uint n=args[0],groups=(n+31)/32;
    if(!i) {
        args[1]=4*groups;args[2]=1;args[3]=1;
        args[4]=4*groups;args[5]=49;args[6]=1;
        args[7]=groups;args[8]=1;args[9]=1;
        args[10]=groups;args[11]=345;args[12]=1;
        args[13]=groups;args[14]=144;args[15]=1;
    }
    if(i<groups*32) batch[i]=xz[retry[i<n?i:0]];
}
kernel void horizon_restore(device const uint *args,device const uint *retry,device const int2 *resolved,device int2 *wet,uint i [[thread_position_in_grid]]) {
    if(i<args[0]) wet[retry[i]]=resolved[i];
}

// Compute an envelope per actual sample, not one screen-sized box times
// the minimum depth over seventeen unrelated rays. A pixel that still sees
// sky above the world cannot make a covered sample below it visible.
kernel void horizon_floors(device const float *depths,constant Camera &cam,device const float *angles,constant Band &b,device atomic_int *floors,device const float2 *intervals,uint pixel [[thread_position_in_grid]]) {
    float4 p=cam.projection;
    float2 uv=float2(pixel%960+.5f,539.5f-pixel/960);
    float2 step=float2(2.f/960,-2.f/540)/p.xy;
    float3 spread=abs(cam.inv[0].xyz)*abs(step.x)+abs(cam.inv[1].xyz)*abs(step.y);
    float3 center=rotate_inv(cam,float3((uv-float2(480,270))*step,-1));
    // First reject the entire pixel. Include all 16 offsets, raster snap
    // at four subpixel bits and roundoff of the two projection products.
    float3 pad=.073f*spread+8.e-6f;
    float3 allRays=.375f*spread+pad;
    float reach=b.nearRadius/length(abs(center.xz)+allRays.xz);
    if(cam.eye.y+(center.y-allRays.y)*reach>333.f || cam.eye.y+(center.y+allRays.y)*reach< -65.f) return;
    for(int phase=0;phase<17;phase++) {
        float depth=depths[phase*960*540+pixel]-2.5e-7f;
        float2 shift=phase?(float2((phase-1)%4,(phase-1)/4)-1.5f)*.25f:float2(0);
        float3 ray=center+cam.inv[0].xyz*(step.x*shift.x)+cam.inv[1].xyz*(step.y*shift.y);
        float lo=length(max(float2(0),abs(ray.xz)-pad.xz)),hi=length(abs(ray.xz)+pad.xz);
        float far=depth>0.f?min(b.farRadius,p.w*hi/(2*depth+(p.z-1))+2.f):b.farRadius;
        if(far<b.nearRadius) continue;
        float a=ray.y-pad.y,c=ray.y+pad.y;
        float bottom=cam.eye.y+min(b.nearRadius*min(a/lo,a/hi),far*min(a/lo,a/hi));
        float top=cam.eye.y+max(b.nearRadius*max(c/lo,c/hi),far*max(c/lo,c/hi));
        if(bottom>333.f || top< -65.f) continue;
        float angle=atan2(ray.x,ray.z),da=asin(length(pad.xz)/lo)+3.e-6f;
        if(angle+da<angles[0] || angle-da>angles[b.columns]) continue;
        int left=lower_bin(angle-da,angles,b.columns+1),right=lower_bin(angle+da,angles,b.columns+1);
        float minSlope=min(a/lo,a/hi),maxSlope=max(c/lo,c/hi);
        // The depth limit belongs to this individual phase. Reusing the
        // smallest Y of a whole slab at greater radii reopens covered rows.
        for(uint k=0;k*b.rowsPerFloor<b.rows;k++) {
            float2 range=intervals[k];
            if(far<range.x) break;
            float end=min(far,range.y);
            float y0=cam.eye.y+min(range.x*minSlope,end*minSlope);
            float y1=cam.eye.y+max(range.x*maxSlope,end*maxSlope);
            // The angular surface bound is at most max(255,248+6)+13.
            if(y0>=270.f || y1< -65.f) continue;
            int low=max(-65,int(floor(y0))-1);
            for(int column=left;column<=right;column++) atomic_fetch_min_explicit(floors+k*b.columns+column,low,memory_order_relaxed);
        }
    }
}

// Stable compaction is required for the reversed-depth tie rule. Each
// subgroup visits a 32 by 16 tile in the original cell order. A scan of
// tile counts then supplies the base for each tile, without a CPU gather.
kernel void horizon_members(device const uchar *active,constant Band &b,device ushort *local,device uint *counts,uint i [[thread_position_in_grid]],uint lane [[thread_index_in_simdgroup]]) {
    uint tile=i/32;
    uint column=(tile%b.tiles)*32+lane, row=(tile/b.tiles)*16;
    uint n=0;
    for(uint k=0;k<16;k++) {
        uint keep=uint(column<b.columns && active[(row+k)*b.columns+column]);
        ushort order=ushort(n+simd_prefix_exclusive_sum(keep));
        local[tile*512+32*k+lane]=keep?order:ushort(65535);
        n+=simd_sum(keep);
    }
    if(lane==0) counts[tile]=n;
}

// In the positive-W half-space the Y extrema of a projected triangle
// occur at vertices. Scissor only the integer/depth pass, with room for
// every jitter, vertex roundoff and raster quantization on both edges.
kernel void horizon_positions(device const ushort *local,device const uint *offsets,device const packed_float3 *positions,device packed_float3 *output,device uint *cells,constant float4x4 *matrices,device atomic_uint *rows,uint i [[thread_position_in_grid]]) {
    if(local[i]==65535) return;
    uint index=offsets[i/512]+local[i];
    cells[index]=i;
    float lo=540.f,hi=0.f;
    for(uint k=0;k<6;k++) {
        float3 pos=positions[6*i+k];
        output[6*index+k]=packed_float3(pos);
        float4 clip=matrices[1]*(matrices[0]*float4(pos,1));
        float error=64.f*FLT_EPSILON*(1.f+length(pos))*(1.f+abs(matrices[1][1].y));
        if(!(clip.w>error) || !all(isfinite(clip))) { lo=0.f;hi=540.f;continue; }
        float q=clip.y/clip.w;
        float y=(1.f+q)*270.f;
        float pad=1.f+270.f*error*(1.f+abs(q))/(clip.w-error);
        lo=min(lo,y-pad);
        hi=max(hi,y+pad);
    }
    uint first=simd_min(uint(floor(clamp(lo,0.f,540.f))));
    uint last=simd_max(uint(ceil(clamp(hi,0.f,540.f))));
    if(simd_is_first()) {
        atomic_fetch_min_explicit(rows,first,memory_order_relaxed);
        atomic_fetch_max_explicit(rows+1,last,memory_order_relaxed);
    }
}
kernel void horizon_mark(device const uint *hits,device atomic_uint *keep,constant uint &n,device const uint *cells,uint i [[thread_position_in_grid]]) {
    uint t=hits[i]-1u;
    if(t<n) atomic_store_explicit(keep+cells[t/2]*2+(t&1u),1u,memory_order_relaxed);
}
