// The only external depth input is the vanilla foreground. In sample
// mode the current run can also prove interior opaque bounds. Those
// rejections only apply to the complete region that supplied the bounds.
struct ProjectionView {
    float4x4 rotation, projection;
    float4 eyeFloor, negativeFraction;
    uint4 layout; // width, height, phases, filter enabled
};

// Over the whole tile, ||d screen/d world|| is at most
// max(fx,fy) * sqrt(1 + max(|xy|/depth)^2) / minDepth.
// Multiply by the diameter of a unit cube. Only use this bound to choose
// culling granularity. Even a subpixel face can contain a real sample.
inline bool subpixel_blocks(constant ProjectionView &v,int2 tile) {
    float3 center=float3(tile.x*16+8,128,tile.y*16+8)-v.eyeFloor.xyz+v.negativeFraction.xyz;
    float3 eye=(v.rotation*float4(center,1)).xyz;
    float3 extent=8.5f*(abs(v.rotation[0].xyz)+abs(v.rotation[2].xyz))+192.5f*abs(v.rotation[1].xyz);
    float near=-eye.z-extent.z;
    if(!(near>0.f)) return false;
    float2 slope=(abs(eye.xy)+extent.xy)/near;
    float2 focal=.5f*float2(v.layout.xy)*abs(float2(v.projection[0][0],v.projection[1][1]));
    return near>sqrt(3.f*(1.f+dot(slope,slope)))*max(focal.x,focal.y)+1.f;
}

struct SampleBounds {
    float2 lo, hi;
    float nearest;
    bool bounded;

    float3 include(constant ProjectionView &view,int3 origin,float3 local,float grid=1.f/16.f) {
        // Match the section-relative vertex transform. Subtract the integer
        // camera origin before converting to float to preserve small offsets.
        float3 relative=float3(origin-int3(view.eyeFloor.xyz));
        float4 v=float4((relative+view.negativeFraction.xyz)+local,1);
        float4 clip=view.projection*(view.rotation*v);
        // Propagate absolute rather than relative error through both products.
        // A relative tolerance on clip.x alone fails near cancellation. Include
        // both translation terms to also cover the alternate addition order.
        float4 inputMagnitude=float4(abs(relative)+abs(view.negativeFraction.xyz)+abs(local),1);
        float4 m=0, e=0;
        for(int k=0;k<4;k++) m+=abs(view.rotation[k])*inputMagnitude[k];
        for(int k=0;k<4;k++) e+=abs(view.projection[k])*m[k];
        e*=32.f*FLT_EPSILON;
        if(!(clip.w>e.w) || !all(isfinite(clip))) { bounded=false; return float3(0); }
        float3 ndc=clip.xyz/clip.w;
        float3 error=(e.xyz+abs(ndc)*e.w)/(clip.w-e.w)+8.f*FLT_EPSILON*(1.f+abs(ndc));
        float2 halfSize=.5f*float2(view.layout.xy);
        float2 pixel=(float2(ndc.x,-ndc.y)+1.f)*halfSize;
        // Include one complete step of the raster grid. The coarser
        // section tests use the four-bit OpenGL minimum.
        float2 padding=halfSize*error.xy+grid;
        if(!all(isfinite(pixel)) || !all(isfinite(error))) { bounded=false; return float3(0); }
        lo=min(lo,pixel-padding);
        hi=max(hi,pixel+padding);
        // With the infinite reversed-Z matrix z_clip = -w + near*2.
        // The transform error of z and w is shared. Bounding them as
        // independent quantities can retain a whole mountain behind a ridge.
        float depth=(1.f+ndc.z+error.z)*.5f;
        if(all(view.projection[0].zw==0.f) && all(view.projection[1].zw==0.f) && all(view.projection[2].zw==float2(1,-1)) && view.projection[3].w==0 && view.projection[3].z>0.f) {
            depth=.5f*view.projection[3].z/(clip.w-e.w)+8.f*FLT_EPSILON;
        }
        nearest=max(nearest,depth);
        return float3(pixel,max(padding.x,padding.y));
    }
    // For N/D at box center with positive D, its change under an offset t
    // is (deltaN - (N/D) deltaD)/(D+deltaD). The numerator is linear,
    // so its absolute maximum needs only the three basis columns.
    void includeBox(constant ProjectionView &v,int3 origin,float3 base,float3 extent) {
        float3 relative=float3(origin-int3(v.eyeFloor.xyz));
        float4 position=float4((relative+v.negativeFraction.xyz)+base,1);
        float4 clip=v.projection*(v.rotation*position);
        float4 mag=float4(abs(relative)+abs(v.negativeFraction.xyz)+abs(base)+extent,1);
        float4 sum=0,error=0;
        for(int k=0;k<4;k++) sum+=abs(v.rotation[k])*mag[k];
        for(int k=0;k<4;k++) error+=abs(v.projection[k])*sum[k];
        error*=48.f*FLT_EPSILON;
        if(!(clip.w>0.f)) { bounded=false;return; }
        float3 center=clip.xyz/clip.w;
        float3 delta=error.xyz+abs(center)*error.w;
        float w=clip.w-error.w;
        for(int k=0;k<3;k++) {
            float4 axis=v.projection*v.rotation[k];
            delta+=abs(axis.xyz-center*axis.w)*extent[k];
            w-=abs(axis.w)*extent[k];
        }
        if(!(w>0.f)) { bounded=false;return; }
        float3 radius=delta/w+12.f*FLT_EPSILON*(1.f+abs(center));
        if(!all(isfinite(center)) || !all(isfinite(radius))) { bounded=false;return; }
        float2 halfSize=.5f*float2(v.layout.xy);
        float2 pixel=halfSize*(1.f+float2(center.x,-center.y));
        float2 padding=halfSize*radius.xy+1.f/16.f;
        lo=pixel-padding;
        hi=pixel+padding;
        nearest=.5f*(1.f+center.z+radius.z);
        if(all(v.projection[0].zw==0.f) && all(v.projection[1].zw==0.f) && all(v.projection[2].zw==float2(1,-1)) && v.projection[3].w==0.f && v.projection[3].z>0.f)
            nearest=.5f*v.projection[3].z/w+8.f*FLT_EPSILON;
    }
    bool needed(constant ProjectionView &view,device const float *foreground,bool limitWork) const {
        if(!bounded) return true;
        int2 size=int2(view.layout.xy);
        if(any(hi<0) || any(lo>float2(size))) return false;
        // In positive W, each triangle projects inside the convex hull of
        // its corners. A subpixel box can still cover a real sample.
        float2 first=max(float2(0),lo),last=min(float2(size),hi);
        if(limitWork && any(last-first>16.f)) return true; // bounded work, keep large faces
        if(view.layout.z==17) {
            // These phases are a center and a complete quarter-pixel lattice.
            // Scan only points in the rectangle, including both boundaries.
            for(int scale=1;scale<=4;scale*=4) {
                int2 a=int2(ceil(first*float(scale)-.5f));
                int2 b=int2(floor(last*float(scale)-.5f));
                for(int y=a.y;y<=b.y;y++) for(int x=a.x;x<=b.x;x++) {
                    uint phase=scale==1?0:1+(x&3)+4*(y&3);
                    uint i=((phase+1)*size.y-1-y/scale)*size.x+x/scale;
                    if(!(foreground[i]>nearest)) return true;
                }
            }
            return false;
        }
        for(uint phase=0;phase<view.layout.z;phase++) {
            float2 offset=phase==0?float2(.5f):(float2((phase-1)%4,(phase-1)/4)+.5f)*.25f;
            int2 a=max(int2(0),int2(ceil(first-offset)));
            int2 b=min(size-1,int2(floor(last-offset)));
            for(int y=a.y;y<=b.y;y++) for(int x=a.x;x<=b.x;x++) {
                uint index=(phase*size.y+size.y-1-y)*size.x+x;
                // Reversed Z with GEQUAL. Ties and indeterminate depths survive.
                if(!(foreground[index]>nearest)) return true;
            }
        }
        return false;
    }
};
enum FaceVisibility { KeepFace, OutsideFace, CheckCoverage };

// CCW in OpenGL becomes negative signed area in top-down pixel coordinates.
// For independent vertex errors bounded by e in either coordinate, expanding
// det(b-a,c-a) gives e times the L1 perimeter for the linear terms and at
// most 6*e*e for the quadratic terms. Preserve any ambiguous orientation.
inline bool stays_back_facing(float2 a,float2 b,float2 c,float e) {
    float2 u=b-a,v=c-a;
    float det=u.x*v.y-u.y*v.x;
    float2 lengthSum=abs(u)+abs(v)+abs(c-b);
    float error=e*(lengthSum.x+lengthSum.y+6.f*e);
    return det>error+16.f*FLT_EPSILON*(error+abs(u.x*v.y)+abs(u.y*v.x));
}

// In sample-relative coordinates a directed edge excludes the sample
// whenever min(a.x*b.y)-max(a.y*b.x)>0. Each product is bilinear and
// takes both extrema at corners of the two coordinate intervals.
inline float minimum_product(float x,float y,float e) {
    return x*y+e*min(e-abs(x+y),-e-abs(x-y));
}
inline bool excluded_edge(float2 a,float2 b,float e) {
    float lower=minimum_product(a.x,b.y,e)+minimum_product(-a.y,b.x,e);
    return lower>32.f*FLT_EPSILON*(1.f+dot(abs(a),abs(b.yx)));
}
inline bool possible_sample(thread const float2 *p,float2 s,float e) {
    float2 a=p[0]-s,b=p[1]-s,c=p[2]-s,d=p[3]-s;
    return !(excluded_edge(a,b,e) || excluded_edge(b,c,e) || excluded_edge(c,a,e)) ||
           !(excluded_edge(c,d,e) || excluded_edge(d,a,e) || excluded_edge(a,c,e));
}

// The sixteen jittered samples are one 4x4 grid plus the regular center.
// Iterate only the grid cells in the projected bounds. At the horizon most
// quads have at most one such point; enumerating all phases is wasted work.
inline FaceVisibility small_face(constant ProjectionView &view,device const float *foreground,thread const SampleBounds &box,thread const float2 *p,float e,float trial,thread uint &phases) {
    uint w=view.layout.x,h=view.layout.y;
    phases=0;
    for(int scale=1;scale<=4;scale*=4) {
        int2 a=int2(ceil(box.lo*float(scale)-.5f));
        int2 b=int2(floor(box.hi*float(scale)-.5f));
        for(int y=a.y;y<=b.y;y++) for(int x=a.x;x<=b.x;x++) {
            float2 sample=(float2(x,y)+.5f)/float(scale);
            if(!possible_sample(p,sample,e)) continue;
            int phase=scale==1?0:1+(x&3)+4*(y&3);
            phases|=1u<<phase;
            uint index=((phase+1)*h-1-y/scale)*w+x/scale;
            if(foreground[index]>box.nearest) continue;
            if(trial>=e || possible_sample(p,sample,trial)) return KeepFace;
        }
    }
    // The smaller footprint proposes removals only. All such faces still
    // pass through the native rasterizer, with depth writes disabled.
    return phases?CheckCoverage:OutsideFace;
}

inline FaceVisibility projected_face(constant ProjectionView &view,device const float *foreground,thread const SampleBounds &box,thread const float2 *p,float e,float2 grid,bool cull,thread uint &phases) {
    phases=0x1ffffu;
    if(!box.bounded) return KeepFace;
    // Clipping can introduce vertices. Only cull triangles wholly inside
    // the viewport for every jitter, with both halves provably facing away.
    if(all(box.lo>.5f) && all(box.hi<float2(view.layout.xy)-.5f)) {
        if(cull && stays_back_facing(p[0],p[1],p[2],e) && stays_back_facing(p[2],p[3],p[0],e)) return OutsideFace;
        if(view.layout.z==17 && all(box.hi-box.lo<=1.f)) return small_face(view,foreground,box,p,e,e-(grid.x-grid.y),phases);
    }
    return box.needed(view,foreground,true)?KeepFace:CheckCoverage;
}

inline FaceVisibility face_visibility(constant ProjectionView &view,device const float *foreground,int3 origin,float3 base,device const LocalBlockQuad &q,float2 grid,thread uint &phases) {
    if(!view.layout.w || q.layer==2) return KeepFace;
    SampleBounds box={float2(INFINITY),float2(-INFINITY),0,true};
    float2 p[4];
    float e=0.f;
    for(int k=0;k<4;k++) {
        float3 local=float3(as_type<float>(q.attributes[k][0]),as_type<float>(q.attributes[k][1]),as_type<float>(q.attributes[k][2]));
        float3 projected=box.include(view,origin,base+local,grid.x);
        p[k]=projected.xy;
        e=max(e,projected.z);
    }
    return projected_face(view,foreground,box,p,e,grid,q.cull>=0,phases);
}

// Coverage needs the same local vertex arithmetic as the final stream,
// but no UVs, colors or lighting. Expand only one OpenGL batch at a time.
// Store the conservative coverage mask in the spare bits of the
// column and height fields. The signed carving index allows fewer than
// 2^28 columns and the build height occupies nine bits.
struct RejectedFace {
    uint key,attributes,model;
    uint column() const device { return key&0x3fffffffu; }
    int y() const device { return int(attributes&511u)-64; }
    uchar state() const device { return uchar(attributes>>9); }
    uint phases() const device { return (attributes>>17)|((key>>30)<<15); }
};
inline RejectedFace rejected_face(uint column,int y,uchar state,uint model,uint phases) {
    return {column|((phases>>15)<<30),uint(y+64)|(uint(state)<<9)|(phases<<17),model};
}
struct RejectedVertex { packed_float3 position; packed_int3 origin; };
static_assert(sizeof(RejectedFace)==12 && sizeof(RejectedVertex)==24,"OpenGL coverage input");
// Each SIMD group reads its inputs before writing exclusive offsets.
// The padded tail contributes zero. Only the top scan writes a sentinel
// here. The add pass propagates that total to every lower level.
kernel void region_scan(device uint2 *offsets,device uint2 *totals,constant uint &n,uint i [[thread_position_in_grid]],uint lane [[thread_index_in_simdgroup]],uint width [[threads_per_simdgroup]]) {
    uint2 value=i<n?offsets[i]:uint2(0);
    uint2 local=simd_prefix_exclusive_sum(value);
    uint2 sum=simd_sum(value);
    if(i<n) offsets[i]=local;
    if(!lane) {
        totals[i/width]=sum;
        if(n<=width) offsets[n]=sum;
    }
}
kernel void region_scan_add(device uint2 *offsets,device const uint2 *prefix,constant uint &n,constant uint &width,uint i [[thread_position_in_grid]]) {
    if(i<n) offsets[i]+=prefix[i/width];
    else offsets[n]=prefix[(n+width-1)/width];
}
