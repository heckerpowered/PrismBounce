// Layout of the fixed camera frustum. Input textures are the 17 opaque depth
// planes of the inner renderer. A full ray bin disables pruning for that bin.
constant uint BINS=1536,STRIDE=1537,RAY_CAP=128;
struct Camera {float4 inv[3];float4 projection;float4 eye;float4 azimuth;};
inline float3 rotate_inv(constant Camera& c,float3 r){return c.inv[0].xyz*r.x+c.inv[1].xyz*r.y+c.inv[2].xyz*r.z;}
kernel void collect_rays(device const float* depth [[buffer(0)]],constant Camera& cam [[buffer(1)]],device atomic_uint* counts [[buffer(2)]],device packed_float3* rays [[buffer(3)]],uint i [[thread_position_in_grid]]){
    uint phase=i/(960*43),pixel=i%(960*43);
    float2 offset=phase==0?float2(.5f):float2(((phase-1)%4+.5f)/4,((phase-1)/4+.5f)/4);
    float2 at=float2(pixel%960,pixel/960+174)+offset;
    float4 p=cam.projection;
    float3 ray=rotate_inv(cam,float3((2*at.x/960-1)/p.x,(1-2*at.y/540)/p.y,-1));
    float3 e=(abs(cam.inv[0].xyz)*(2.f/(960*p.x))+abs(cam.inv[1].xyz)*(2.f/(540*p.y)))*.066f+2e-7f;
    float h0=length(max(float2(0),abs(ray.xz)-e.xz)),h1=length(abs(ray.xz)+e.xz);
    float s0=min((ray.y-e.y)/h0,(ray.y-e.y)/h1),s1=max((ray.y+e.y)/h0,(ray.y+e.y)/h1);
    float z=depth[i]-2.5e-7f;float far=z>0?p.w*h1/(2*z+p.z-1):cam.eye.w+2.f;
    float near=cam.azimuth.w-2.f;
    if(far<near || min(near*s0,cam.eye.w*s0)>333-cam.eye.y || max(near*s1,cam.eye.w*s1)<-65-cam.eye.y)return;
    float ang=atan2(ray.x,ray.z);float center=cam.azimuth.x+.82f;
    if(ang-center>M_PI_F)ang-=2*M_PI_F;else if(ang-center< -M_PI_F)ang+=2*M_PI_F;
    float da=asin(length(e.xz)/h0)+3e-7f;
    int left=max(0,int(floor((ang-da-cam.azimuth.x)*cam.azimuth.y-.0005f)));
    int right=min(int(BINS)-1,int(floor((ang+da-cam.azimuth.x)*cam.azimuth.y+.0005f)));
    for(int c=left;c<=right;++c){
        uint j=atomic_fetch_add_explicit(counts+c,1,memory_order_relaxed);
        if(j<RAY_CAP)rays[c*RAY_CAP+j]=packed_float3(s0,s1,far);
    }
}
inline bool crosses(device const packed_float3* rays,uint n,float a,float b,float ylo,float yhi,float eye){
    if(n>RAY_CAP)return true;
    for(uint j=0;j<n;++j){
        float3 ray=rays[j];
        if(a<=ray.z && eye+min(a*ray.x,b*ray.x)<=yhi && eye+max(a*ray.y,b*ray.y)>=ylo)return true;
    }
    return false;
}
kernel void possible_cells(device const Wide* r [[buffer(0)]],device atomic_uint* counts [[buffer(1)]],device const packed_float3* rays [[buffer(2)]],constant Camera& cam [[buffer(3)]],device uchar* possible [[buffer(4)]],uint i [[thread_position_in_grid]]){
    uint ring=i/BINS,az=i%BINS,n=atomic_load_explicit(counts+az,memory_order_relaxed);
    possible[i]=crosses(rays+az*RAY_CAP,n,r[ring].hi*.9999998f-1.f,r[ring+1].hi+1.f,-65.f,333.f,cam.eye.y);
}
struct Bearing{Wide sn,cs;};
inline Wide polar_coord(Wide radius,Wide trig,float origin){return Wide(origin)+radius*trig;}
kernel void gather_columns(device const uchar* possible [[buffer(0)]],device const Wide* r [[buffer(1)]],device const Bearing* az [[buffer(2)]],constant Camera& cam [[buffer(3)]],device atomic_uint* count [[buffer(4)]],device uint* ids [[buffer(5)]],device int2* xz [[buffer(6)]],constant uint& nr [[buffer(7)]],uint i [[thread_position_in_grid]]){
    uint row=i/STRIDE,c=i%STRIDE;
    bool active=(row<nr && c<BINS && possible[row*BINS+c]) || (row>0 && c<BINS && possible[(row-1)*BINS+c])
             || (row<nr && c>0 && possible[row*BINS+c-1]) || (row>0 && c>0 && possible[(row-1)*BINS+c-1]);
    if(!active)return;
    uint j=atomic_fetch_add_explicit(count,1,memory_order_relaxed);ids[j]=i;
    xz[j]=int2(mth_floor(polar_coord(r[row],az[c].sn,cam.eye.x)),mth_floor(polar_coord(r[row],az[c].cs,cam.eye.z)));
}
kernel void scatter_surface(device const int* records [[buffer(0)]],device const uint* ids [[buffer(1)]],constant uint& start [[buffer(2)]],device int4* attributes [[buffer(3)]],uint i [[thread_position_in_grid]]){
    device const int* p=records+6*i;
    attributes[ids[start+i]]=int4(p[3],p[4],p[5],p[2]);
}
struct Quad {uint id;int ox,oz;uint verts[28];};
kernel void emit_quads(device const uchar* possible [[buffer(0)]],device const Wide* r [[buffer(1)]],device const Bearing* az [[buffer(2)]],constant Camera& cam [[buffer(3)]],device atomic_uint* counts [[buffer(4)]],device const packed_float3* rays [[buffer(5)]],device const int4* attrs [[buffer(6)]],device const float4* atlas [[buffer(7)]],device atomic_uint* total [[buffer(8)]],device Quad* quads [[buffer(9)]],constant uint& countOnly [[buffer(10)]],uint i [[thread_position_in_grid]]){
    if(!possible[i])return;
    uint row=i/BINS,c=i%BINS,v0=row*STRIDE+c;int4 h=int4(attrs[v0].x,attrs[v0+1].x,attrs[v0+1+STRIDE].x,attrs[v0+STRIDE].x);
    uint n=atomic_load_explicit(counts+c,memory_order_relaxed);
    if(!crosses(rays+c*RAY_CAP,n,r[row].hi*.9999998f-1.f,r[row+1].hi+1.f,min(min(h.x,h.y),min(h.z,h.w)),max(max(h.x,h.y),max(h.z,h.w)),cam.eye.y))return;
    uint j=atomic_fetch_add_explicit(total,1,memory_order_relaxed);
    if(countOnly)return;
    device Quad& out=quads[j];out.id=i;
    uint midr=(row&~31u)+16,midc=(c&~31u)+16;
    int ox=mth_floor(polar_coord(r[midr],az[midc].sn,cam.eye.x))&~15,oz=mth_floor(polar_coord(r[midr],az[midc].cs,cam.eye.z))&~15;
    out.ox=ox;out.oz=oz;float4 uv=atlas[attrs[v0].y];
    for(uint k=0;k<4;++k){
        uint rc=row+(k>=2),ac=c+(k==1 || k==2);device uint* v=out.verts+7*k;
        v[0]=as_type<uint>(float(polar_coord(r[rc],az[ac].sn,cam.eye.x)-Wide(ox)));
        v[1]=as_type<uint>(float(h[k]-64));v[2]=as_type<uint>(float(polar_coord(r[rc],az[ac].cs,cam.eye.z)-Wide(oz)));
        v[3]=uint(attrs[v0].z);
        v[4]=as_type<uint>(uv.x+(uv.z-uv.x)*((k==1 || k==2)?.97f:.03f));
        v[5]=as_type<uint>(uv.y+(uv.w-uv.y)*(k>=2?.97f:.03f));v[6]=0xf00000u;
    }
}

// The least admissible height for a cell must hold for at least one of its four
// corners. A low corner may still belong to a visible cell, so the exact pass
// always keeps all four corners of every surviving cell.
kernel void candidate_floors(device const Wide* radii, device const atomic_uint* counts, device const packed_float3* rays, constant Camera& cam, device int* floors, uint i [[thread_position_in_grid]]) {
    uint row=i/BINS, c=i%BINS, n=atomic_load_explicit(counts+c,memory_order_relaxed);
    float a=radii[row].hi*.9999998f-1.f, b=radii[row+1].hi+1.f;
    int low=512;
    if(n>RAY_CAP) low=-65;
    else for(uint j=0;j<n;++j){
        float3 ray=rays[c*RAY_CAP+j];
        float bottom=cam.eye.y+min(a*ray.x,b*ray.x),top=cam.eye.y+max(a*ray.y,b*ray.y);
        if(a<=ray.z && bottom<=333 && top>=-65) low=min(low,int(floor(bottom))-1);
    }
    floors[i]=low;
}

kernel void coarse_cutoffs(device const uint* ids,device const int* floors,constant uint& nr,device short* cutoffs,uint i [[thread_position_in_grid]]){
    uint row=ids[i]/STRIDE,c=ids[i]%STRIDE;
    int low=512;
    if(row<nr && c<BINS)low=min(low,floors[row*BINS+c]);
    if(row<nr && c>0)low=min(low,floors[row*BINS+c-1]);
    if(row>0 && c<BINS)low=min(low,floors[(row-1)*BINS+c]);
    if(row>0 && c>0)low=min(low,floors[(row-1)*BINS+c-1]);
    cutoffs[i]=short(clamp(low-13,-64,319));
}

// Above Y=256 the stock graph's top slide makes every body knot negative.
// Between -40 and 248 a sufficiently negative node 62 implies that the
// cave entrance minimum and both slide endpoints remain negative. Requiring
// clearance at all eight knots also covers rounding during interpolation.
kernel void solid_ceiling(device const int2* xz, device const PerlinOctave* oct, device const StackLayer* layers,device const short* cutoffs,device short* ceilings,uint k [[thread_position_in_grid]]){
    int cut=cutoffs[k/4],upper=max(-33,cut-1);
    if(cut<=255){
        int2 p=(xz[k/4]&~3)+int2(4*((k>>1)&1),4*(k&1));
        RouterTables t{oct,layers};ColumnA c{t,p.x,0,p.y};
        float col[4]={c.n36(),c.n47(),c.n54(),0.f};
        for(int y=248;y>=max(-40,cut&~7);y-=8){
            CornerEval e{t,p.x,y,p.y,col};
            float trend=e.n59();
            // Node 60's exported range is +/-2.167063. The wider guard
            // also covers compensated coordinates and float accumulation.
            if(trend>=-996.f && trend< -3.25f)continue;
            float ridge=e.n62();
            if(!(ridge>=-1000.f && ridge<-.25f)){upper=max(upper,y+7);break;}
        }
    }
    ceilings[k]=short(min(255,upper));
}

// For any of the four horizontal aquifer cells, the 13-site fluid stencil
// includes an offset back into the same base cell. Its x/z jitter is 0..9
// blocks, hence one of these nine volume-path quart positions. A partial
// fluid level cannot exceed the minimum of its stencil; global levels are
// at most 63. Six blocks above both levels, both states are air and each
// pairwise barrier pressure is negative even with a positive similarity.
kernel void fluid_ceiling(device const int2* xz,device const PerlinOctave* oct,device const StackLayer* layers,device const short* cutoffs,device short* levels,uint i [[thread_position_in_grid]]){
    uint q=i/9,j=i%9;
    int upper=248;
    if(cutoffs[q]<=254){
        int2 quart=4*aq_origin(xz[q])+int2(j%3,j/3);
        RouterTables t{oct,layers};
        upper=int(fts_volume(t,quart.x*4,quart.y*4));
    }
    levels[i]=short(max(63,upper)+6);
}

kernel void combine_ceilings(device const uint* ids,device const short* solid,device const short* fluid,device short* top,uint i [[thread_position_in_grid]]){
    int highest=-65;
    for(uint k=0;k<4;++k) highest=max(highest,int(solid[4*i+k]));
    for(uint k=0;k<9;++k) highest=max(highest,int(fluid[9*i+k]));
    top[ids[i]]=short(highest+13);
}
kernel void narrow_cells(device const Wide* radii,device const int* floors,device const short* top,device uchar* possible,uint i [[thread_position_in_grid]]){
    if(!possible[i])return;
    uint p=i+i/BINS;
    int hi=max(max(top[p],top[p+1]),max(top[p+STRIDE],top[p+STRIDE+1]));
    possible[i]=hi>=floors[i];
}
