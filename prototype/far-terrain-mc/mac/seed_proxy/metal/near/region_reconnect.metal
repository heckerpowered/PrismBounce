// Persistent surface identity for a path sample. A compacted draw index
// and a camera-relative float position are both invalid across views.
// The caller advances the world/resource revisions on any change to the
// represented geometry, light transport or model/texture mapping.
struct FarAnchor {
    int4 block;
    float4 offset;
    float4 normal;
    uint2 primitive; // face and template/half, independent of the draw stream
    uint2 revision;
};
static_assert(sizeof(FarAnchor)==64,"Far path anchor ABI");

kernel void far_anchors(device const FarHit *hits,device FarAnchor *anchors,constant uint2 &revision,uint id [[thread_position_in_grid]]) {
    FarHit h=hits[id];
    FarAnchor a={};
    a.revision=revision;
    if(h.status==FAR_UNRESOLVED || h.status==FAR_INACTIVE) a.block.w=-1;
    if(h.status==FAR_HIT) {
        a.block=h.block;
        a.offset=float4(h.point.xyz,0.f);
        a.normal=h.normal;
        a.primitive=uint2(h.face,h.model);
    }
    anchors[id]=a;
}

// Re-evaluate the cosine proposal in area measure at the current receiver.
// A zero density rejects a candidate. A negative density requires more
// world data. Only a positive density issues a finite visibility segment.
// options = {minimum path length, maximum distance, normal bias, unused}.
kernel void far_reconnect(device const FarHit *receivers,device const FarAnchor *history,device FarRay *segments,device float *density,constant uint2 &revision,constant float4 &options,constant int4 &domain,device const int *tiles,device RegionColumn *cols,device const Occupancy *occupancy,device const uchar *owners,device atomic_uint *sites,device atomic_uint *overflow,constant uint &capacity,device const LocalBlockQuad *models,device const uint *ranges,device const uchar *sides,device const uint *stamps,uint id [[thread_position_in_grid]]) {
    FarHit h=receivers[id];
    FarAnchor a=history[id];
    segments[id]=FarRay{int4(0,0,0,-1),float4(0),float4(0,1,0,0)};
    density[id]=0.f;
    if(any(a.revision!=revision)) return;
    if(h.status==FAR_UNRESOLVED || (h.status==FAR_HIT && a.block.w<0)) { density[id]=-1.f;return; }
    if(h.status!=FAR_HIT || !a.block.w || a.block.w>=int(StateCount)) return;
    // These samples require dielectric path replay, not a diffuse connection.
    if(h.block.w==Water || h.block.w==Ice || a.block.w==Water || a.block.w==Ice) return;
    float3 normal=a.normal.xyz*a.normal.w;
    float3 receiver=h.normal.xyz*h.normal.w;
    float3 delta=float3(a.block.xyz-h.block.xyz)+(a.offset.xyz-h.point.xyz);
    float d2=dot(delta,delta);
    if(!(d2>=options.x*options.x && d2<=options.y*options.y)) return;
    float3 direction=delta*rsqrt(d2);
    float pdf=max(0.f,dot(receiver,direction))*max(0.f,dot(normal,-direction))/(M_PI_F*d2);
    if(!(pdf>0.f) || !isfinite(pdf)) return;
    Region r{domain,tiles,cols,nullptr,0,{occupancy,{sites,overflow,capacity}},stamps};
    int j=r.index(a.block.xz);
    if(j<0 || !owners[j/256]) { density[id]=-1.f;return; }
    uint state=r.model(j,a.block.y,r.block(j,a.block.y));
    if(state!=a.block.w) return;
    uint range=state*4+model_variant(a.block.xyz);
    uint model=a.primitive.y/2;
    if(model<ranges[range] || model>=ranges[range+1]) return;
    device const LocalBlockQuad &q=models[model];
    if(uint(q.face)!=a.primitive.x) return;
    if(q.cull>=0) {
        int3 neighbor=a.block.xyz+side_offset[q.cull];
        int k=r.index(neighbor.xz);
        if(k<0 || !owners[k/256]) { density[id]=-1.f;return; }
        uint adj[6]={};
        adj[q.cull]=r.neighborModel(k,neighbor.y);
        if(!model_face_visible(state,q.cull,adj,sides,StateCount)) return;
    }
    float3 start=h.point.xyz+receiver*options.z;
    float3 segment=delta+(normal-receiver)*options.z;
    float t=length(segment);
    if(!(t>=options.x)) return;
    density[id]=pdf;
    segments[id]=FarRay{int4(h.block.xyz,REQUIRE_COVERAGE|OPEN_ENDPOINT),float4(start,0.f),float4(segment/t,t)};
}
