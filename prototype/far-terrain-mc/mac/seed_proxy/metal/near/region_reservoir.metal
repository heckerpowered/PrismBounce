// Area-measure reservoirs for main's deferred and deferred1 passes. The
// receiver's reprojection and normal/depth tests happen before this step.
// Never feed the spatial result into the next frame's temporal history.
struct FarBounce {
    FarAnchor anchor;
    float4 outgoing; // outgoing path radiance, normalized reservoir weight
    float count;
    uint complete;
    uint2 reserved;
};
static_assert(sizeof(FarBounce)==96,"far bounce history layout");

enum FarProposalKind : uint { FRESH_PATH, TEMPORAL_PATH, SPATIAL_CENTER, SPATIAL_NEIGHBOR };
struct FarProposal {
    uint source,kind;
    float historyLimit,draw;
};

// Write one fresh record per active receiver. An escaped path counts as
// one draw. A missing continuation is retried with its original samples.
kernel void far_fresh_bounces(device const FarAnchor *anchors,device const float4 *outgoing,device FarBounce *sources,constant uint2 &revision,uint i [[thread_position_in_grid]]) {
    FarAnchor a=anchors[i];
    float4 value=outgoing[i];
    FarBounce b={};
    b.anchor=a;
    b.anchor.revision=revision;
    if(a.block.w>=0 && all(a.revision==revision) && value.w==1.f && all(isfinite(value.xyz))) {
        b.outgoing=float4(max(value.xyz,0.f),0.f);
        b.count=1.f;
        b.complete=1;
    }
    sources[i]=b;
}

// Inputs for each receiver form one contiguous range. The temporal pass
// uses a fresh proposal followed by optional history. The spatial pass
// reads only temporal records, center first. For each proposal i, density
// and segments are the outputs of far_reconnect at the current receiver.
// A zero-weight proposal counts even if it has no anchor. Only the selected
// segment needs a visibility query. All source and output banks are disjoint.
kernel void far_resample_bounces(device const FarBounce *sources,device const FarProposal *proposals,device const uint2 *spans,device const float *density,device const FarRay *segments,constant uint2 &revision,device FarBounce *output,device FarRay *visibility,device float *selectedDensity,uint id [[thread_position_in_grid]]) {
    uint2 range=spans[id];
    FarBounce r={};
    r.anchor.revision=revision;
    r.complete=1;
    float sum=0.f,target=0.f,pdf=0.f;
    FarRay ray={int4(0,0,0,-1),float4(0),float4(0,1,0,0)};
    for(uint k=0;k<range.y;k++) {
        uint i=range.x+k;
        FarProposal q=proposals[i];
        FarBounce s=sources[q.source];
        bool fresh=q.kind==FRESH_PATH;
        if(any(s.anchor.revision!=revision)) {
            if(fresh || q.kind==SPATIAL_CENTER) r.complete=0;
            continue;
        }
        if(!s.complete) { r.complete=0;break; }
        float count=fresh?1.f:s.count;
        if(q.kind==TEMPORAL_PATH) count=min(count,q.historyLimit);
        if(q.kind==SPATIAL_NEIGHBOR) count=min(count,4.f);
        if(count<=0.f) continue;
        if(!fresh && s.outgoing.w<=0.f) { r.count+=count;continue; }
        float p=density[i];
        if(!isfinite(p) || p<0.f) { r.complete=0;break; }
        // Invalid reconnections are rejected. A fresh miss still consumes
        // its sample. Cosine sampling cancels the fresh geometric factor.
        if(p==0.f) { if(fresh) r.count+=count;continue; }
        float3 weights=float3(.2126f,.7152f,.0722f);
        float value=dot(s.outgoing.xyz*p,weights);
        float w=fresh?dot(s.outgoing.xyz,weights):value*s.outgoing.w*count;
        r.count+=count;
        sum+=w;
        if(!isfinite(sum) || !isfinite(value)) { r.complete=0;break; }
        if(w>0.f && q.draw*sum<w) {
            target=value;
            r.anchor=s.anchor;
            r.outgoing.xyz=s.outgoing.xyz;
            pdf=p;
            ray=segments[i];
        }
    }
    float denominator=target*r.count;
    if(!r.complete) {
        r.count=0.f;
        pdf=0.f;
        ray.cell.w=-1;
    } else if(denominator>0.f) r.outgoing.w=min(sum/denominator,20000.f);
    output[id]=r;
    selectedDensity[id]=pdf;
    visibility[id]=ray;
}

// Call after tracing the selected spatial segments with REQUIRE_COVERAGE.
// W=0 suspends accumulation. A real obstruction resolves to black with W=1.
kernel void far_resolve_bounces(device const FarBounce *selected,device const float *density,device const FarHit *blockers,device float4 *indirect,uint i [[thread_position_in_grid]]) {
    FarBounce b=selected[i];
    indirect[i]=float4(0);
    if(!b.complete || b.count<=0.f) return;
    float3 value=0;
    if(b.outgoing.w>0.f) {
        uint status=blockers[i].status;
        if(status==FAR_MISS) value=min(b.outgoing.xyz*density[i]*b.outgoing.w,3.f);
        else if(status!=FAR_HIT) return;
    }
    indirect[i]=float4(value,1.f);
}
