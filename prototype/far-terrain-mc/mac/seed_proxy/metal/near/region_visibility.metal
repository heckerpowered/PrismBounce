// A lower bound on the nearest occluder in reversed depth, valid for an
// entire pixel (center and all jitter phases). A section survives a tie.
kernel void region_pixel_depth(constant ProjectionView &view,device const float *foreground,device atomic_uint *bounds,uint id [[thread_position_in_grid]]) {
    uint w=view.layout.x,h=view.layout.y;
    uint i=(h-1-id/w)*w+id%w;
    if(view.layout.w&4u) {
        for(uint p=0;p<view.layout.z;p++,i+=w*h) atomic_store_explicit(bounds+i,as_type<uint>(max(0.f,foreground[i])),memory_order_relaxed);
        return;
    }
    float z=1.f;
    for(uint p=0;p<view.layout.z;p++,i+=w*h) z=min(z,max(0.f,foreground[i]));
    atomic_store_explicit(bounds+id,as_type<uint>(z),memory_order_relaxed);
}

// Intersect the cone for a complete pixel with a common opaque volume of
// sixteen columns. All four corner rays must be strictly inside at the
// SAME parameter. An empty interval provides no evidence of occlusion.
inline bool interior_interval(float3 position,float3 extent,float3 slope,float3 spread,thread float &exit) {
    float entry=0;
    exit=INFINITY;
    for(int a=0;a<3;a++) for(int s=-1;s<=1;s+=2) {
        float k=s*slope[a]+spread[a], b=extent[a]+s*position[a];
        if(k>0.f) exit=min(exit,b/k);
        else if(k<0.f) entry=max(entry,b/k);
        else if(b<=0) return false;
    }
    if(!(entry+.001f<exit) || !isfinite(exit)) return false;
    exit=entry+(exit-entry)*.5f;
    return true;
}
kernel void region_opaque_depth(constant ProjectionView &view,device const int2 *chunks,device const uchar *farFlag,device const RegionColumn *cols,device const StateInfo *info,device atomic_uint *bounds,uint id [[thread_position_in_grid]]) {
    int tile=id>>4;
    if(!farFlag[tile]) return;
    int2 off=int2(id&3,(id>>2)&3)*4;
    int2 p=chunks[tile]*16+off;
    int bottom=-64,top=320;
    for(int k=0;k<16;k++) {
        device const RegionColumn &c=cols[tile*256+(off.y+(k>>2))*16+off.x+(k&3)];
        uint solid=c.rock;
        int start=int(ctz(solid));
        if(start>=32) return;
        int d=start;
        for(;d<32 && ((solid>>d)&1u);d++) {
            uchar s=d?c.strata[d-1]:c.soil;
            if(stamped_kind(s) || !(info[s].renderFlags&2) || info[s].opacity!=15) break;
        }
        bottom=max(bottom,c.y+1-d);
        top=min(top,c.y+1-start);
        if(bottom>=top) return;
    }
    int3 origin=int3(p.x,bottom,p.y);
    float3 extent=float3(2,.5f*float(top-bottom),2);
    float3 center=float3(origin-int3(view.eyeFloor.xyz))+view.negativeFraction.xyz+extent;
    float4 clip=view.projection*(view.rotation*float4(center,1));
    if(clip.w<length(extent)+1.f) return;
    int2 size=int2(view.layout.xy);
    float2 halfSize=.5f*float2(size);
    float2 focal=halfSize*float2(view.projection[0][0],view.projection[1][1]);
    float2 shift=float2(view.projection[2][0],view.projection[2][1]);
    // Bounds of the projection of a positive-W box are attained at its
    // vertices. Using a sphere here wastes most work on narrow tall cliffs.
    float2 lo=INFINITY,hi=-INFINITY;
    for(uint k=0;k<8;k++) {
        float3 p=center+(float3(k&1,(k>>1)&1,k>>2)*2.f-1.f)*extent;
        float4 v=view.projection*(view.rotation*float4(p,1));
        float2 uv=halfSize*(1.f+float2(v.x,-v.y)/v.w);
        lo=min(lo,uv);
        hi=max(hi,uv);
    }
    int2 first=max(int2(0),int2(floor(lo-.1f)));
    int2 last=min(size-1,int2(floor(hi+.1f)));
    if(any(last<first) || any(last-first>256)) return;
    float4x4 basis=transpose(view.rotation);
    bool individual=(view.layout.w&4u)!=0;
    float3 spread=(individual?.083f:.625f)*(abs(basis[0].xyz)/focal.x+abs(basis[1].xyz)/focal.y)+.00002f;
    uint phases=individual?view.layout.z:1;
    for(int y=first.y;y<=last.y;y++) for(int x=first.x;x<=last.x;x++) {
        for(uint phase=0;phase<phases;phase++) {
            float2 offset=phase==0?float2(.5f):(float2((phase-1)%4,(phase-1)/4)+.5f)*.25f;
            float2 uv=((float2(x,y)+offset-halfSize)*float2(1,-1)+halfSize*shift)/focal;
            float3 slope=(basis*float4(uv,-1,0)).xyz;
            float t;
            if(!interior_interval(center,extent-.002f,slope,spread,t)) continue;
            float z=.5f*((1.f-view.projection[2][2])+view.projection[3][2]/t)-.000001f;
            int row=individual?(int(phase)+1)*size.y-1-y:y;
            if(z>0.f && z<1.f) atomic_fetch_max_explicit(bounds+row*size.x+x,as_type<uint>(z),memory_order_relaxed);
        }
    }
}

kernel void region_sections(constant ProjectionView &view,device const int2 *chunks,device const uchar *farFlag,device const atomic_uint *bounds,device uint *active,uint id [[thread_position_in_grid]]) {
    uint tile=id>>5,level=id&31u;
    bool needed=false;
    if(level<24 && farFlag[tile]) {
        int2 xz=chunks[tile]*16;
        int3 origin=int3(xz.x,int(level)*16-64,xz.y);
        SampleBounds box={float2(INFINITY),float2(-INFINITY),0,true};
        for(int k=0;k<8;k++) {
            float3 p=float3(k&1,(k>>1)&1,(k>>2)&1)*17.f-.5f;
            box.include(view,origin,p);
        }
        int2 size=int2(view.layout.xy);
        needed=!box.bounded;
        if(!needed && all(box.hi>=0.f) && all(box.lo<float2(size))) {
            int2 a=int2(max(float2(0),floor(box.lo))), b=int2(min(float2(size-1),floor(box.hi)));
            for(int y=a.y;y<=b.y && !needed;y++) for(int x=a.x;x<=b.x;x++) {
                uint z=atomic_load_explicit(bounds+y*size.x+x,memory_order_relaxed);
                if(!(as_type<float>(z)>box.nearest)) { needed=true;break; }
            }
        }
    }
    uint mask=simd_or(needed?1u<<level:0u);
    if(!level) active[tile]=mask;
}

// Keep the same section-relative coordinates and face order. A visible
// 4x4 column group no longer enables all 256 columns of its parent section.
kernel void region_column_sections(constant ProjectionView &view,device const int2 *chunks,device const uchar *farFlag,device const float *bounds,device atomic_uint *active,device const RegionColumn *cols,device uint4 *meshMask,uint j [[thread_position_in_grid]],uint lane [[thread_index_in_simdgroup]]) {
    uint tile=j/(16*32);
    if(!farFlag[tile]) return;
    uint group=(j>>5)&15;
    int2 off=int2(group&3,group>>2)*4;
    int2 p=chunks[tile]*16+off;
    int c=int(tile)*256+(off.y+int((lane>>2)&3))*16+off.x+int(lane&3);
    int highest=min(319,simd_max(cols[c].y+int(cols[c].high)));
    int base=int(lane)*16-64;
    uint bits=0;
    int3 origin=int3(p.x-off.x,base,p.y-off.y);
    for(int dy=0;dy<16 && base+dy<=highest;dy+=4) {
        SampleBounds box={float2(INFINITY),float2(-INFINITY),0,true};
        float3 extent=float3(2.5f,.5f*float(min(3,highest-base-dy)+2),2.5f);
        box.includeBox(view,origin,float3(off.x,dy,off.y)+extent-.5f,extent);
        if(box.needed(view,bounds,false)) bits|=1u<<(dy>>2);
    }
    uint part=bits<<(4*(lane&7));
    uint sections=simd_or(bits?1u<<lane:0u);
    uint4 mask=uint4(sections,simd_or(lane<8?part:0u),simd_or(lane>=8 && lane<16?part:0u),simd_or(lane>=16?part:0u));
    if(!lane) {
        meshMask[tile*16+group]=mask;
        if(sections) atomic_fetch_or_explicit(active+tile,sections,memory_order_relaxed);
    }
}
