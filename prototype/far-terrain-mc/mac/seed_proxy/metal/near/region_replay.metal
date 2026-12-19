// Native scene ReSTIR replays random numbers at the current receiver.
// A screen draw index is not a surface identity: both compaction and
// chunk streaming can renumber the triangles between two history banks.
struct FarPathSource {
    int4 block;              // integer world block and state
    uint2 primitive;         // model face, template and triangle half
    uint2 revision;          // generation and resources
    uint seed;
    float correction;
    float depth;             // linear depth in the publishing camera
    uint valid;
};
static_assert(sizeof(FarPathSource)==48,"Far path source ABI");

struct FarPathGroup {
    float3 radiance;
    float target,weightSum;
    uint groups;
    bool complete;
};
inline float far_path_target(float3 L) {
    return max(0.f,dot(L,float3(.2126f,.7152f,.0722f)));
}

// For an accepted source the renderer must call its ordinary tracePath
// with (stream,index,scramble)=(source.seed,source.seed,0x63c437b5).
// Reprojection and tile choice belong to the caller, using the camera
// stored in the read bank. No old radiance, direction or hit is replayed.
inline bool far_compatible(thread const FarPathSource &source,thread const FarHit &receiver,uint2 revision,float previousDepth) {
    if(!source.valid || receiver.status!=FAR_HIT || any(source.revision!=revision)) return false;
    if(any(source.block!=receiver.block) || any(source.primitive!=uint2(receiver.face,receiver.model))) return false;
    if(!(previousDepth>0.f) || !isfinite(previousDepth) || !(source.correction>0.f && source.correction<=8.f)) return false;
    return abs(source.depth-previousDepth)<=max(.1f,.05f*previousDepth);
}

// A sample's W is one for a completed path, zero for missing world data.
// Publishing is separate from selection at the receiver. Keeping a 1/8
// uniform component in publication preserves support even for black paths.
inline FarPathGroup far_fresh_paths(thread const FarHit &receiver,uint2 revision,float depth,uint2 seeds,float4 a,float4 b,float draw,thread FarPathSource &published) {
    published={};
    FarPathGroup r={};
    if(receiver.status!=FAR_HIT || !(depth>0.f) || !isfinite(depth)) return r;
    if(a.w!=1.f || b.w!=1.f || !all(isfinite(a)) || !all(isfinite(b))) return r;
    float ta=far_path_target(a.xyz),tb=far_path_target(b.xyz);
    float sum=ta+tb;
    if(!isfinite(sum)) return r;
    float pick=sum>0.f?ta/sum:.5f;
    float proposal=mix(.5f,pick,.875f);
    bool first=draw<proposal;
    float correction=.5f/(first?proposal:1.f-proposal);
    published=FarPathSource{receiver.block,uint2(receiver.face,receiver.model),revision,first?seeds.x:seeds.y,correction,depth,1};
    return FarPathGroup{draw<pick?a.xyz:b.xyz,draw<pick?ta:tb,.5f*sum,1,true};
}

// Call once per admitted proposal, even if it contributes zero. A missing
// segment suspends the estimate. Dropping just the unlucky seed would bias
// the result. Resume with the same receiver and draws after filling the gap.
inline void far_merge_replay(thread FarPathGroup &r,float4 replay,float correction,float draw) {
    if(!r.complete) return;
    if(replay.w!=1.f || !all(isfinite(replay)) || !(correction>0.f && correction<=8.f)) { r.complete=false;return; }
    float target=far_path_target(replay.xyz);
    float weight=correction*target;
    r.weightSum+=weight;
    r.groups++;
    if(!isfinite(r.weightSum)) { r.complete=false;return; }
    if(draw*r.weightSum<weight) {
        r.radiance=replay.xyz;
        r.target=target;
    }
}
inline float4 far_resolve_paths(thread const FarPathGroup &r) {
    if(!r.complete || !r.groups) return float4(0);
    if(r.target<=0.f) return float4(0,0,0,1);
    return float4(r.radiance*(r.weightSum/(float(r.groups)*r.target)),1);
}

// Separate read and write banks. A caller may invoke this for a reprojected
// center tile and a neighbor. Reuse is decided before tracing, independently
// of the stored seed. Option 0 requests replay, 1 skips, 2 needs world data.
struct FarReplayRequest {
    uint receiver,source;
    float previousDepth;
    uint enabled;
};
kernel void far_replay_paths(device const FarHit *receivers,device const FarPathSource *history,device const FarReplayRequest *requests,constant uint2 &revision,device uint4 *plans,uint id [[thread_position_in_grid]]) {
    FarReplayRequest q=requests[id];
    plans[id]=uint4(0,0,0,1);
    if(!q.enabled) return;
    FarHit h=receivers[q.receiver];
    if(h.status==FAR_UNRESOLVED) { plans[id]=uint4(0,0,0,2);return; }
    FarPathSource s=history[q.source];
    if(far_compatible(s,h,revision,q.previousDepth)) plans[id]=uint4(q.receiver,s.seed,as_type<uint>(s.correction),0);
}

// One source per publishing lane. Call after evaluating the pair of fresh
// seeds and before any merges. Only this buffer can become next history.
kernel void far_publish_paths(device const FarHit *receivers,device const uint2 *seeds,device const float4 *fresh,device const float4 *draws,constant uint2 &revision,device FarPathSource *published,uint id [[thread_position_in_grid]]) {
    FarHit h=receivers[id];
    FarPathSource s;
    far_fresh_paths(h,revision,draws[id].x,seeds[id],fresh[2*id],fresh[2*id+1],draws[id].y,s);
    published[id]=s;
}

// Each receiver supplies two plans and two replay slots (center,neighbor).
// The four draw values are linear depth and the fresh/center/neighbor draws.
// Callers leave rejected replay slots uninitialized. The result's W flag
// distinguishes a resolved black estimate from a pending world query.
kernel void far_resample_paths(device const FarHit *receivers,device const uint2 *seeds,device const float4 *fresh,device const float4 *draws,constant uint2 &revision,device const uint4 *plans,device const float4 *replayed,device float4 *out,uint id [[thread_position_in_grid]]) {
    FarHit h=receivers[id];
    FarPathSource unused;
    float4 u=draws[id];
    FarPathGroup r=far_fresh_paths(h,revision,u.x,seeds[id],fresh[2*id],fresh[2*id+1],u.y,unused);
    for(uint k=0;k<2;k++) {
        uint index=2*id+k;
        uint4 plan=plans[index];
        if(plan.w==1) continue;
        if(plan.w!=0 || plan.x!=id) { r.complete=false;break; }
        far_merge_replay(r,replayed[index],as_type<float>(plan.z),u[2+k]);
    }
    out[id]=far_resolve_paths(r);
}
