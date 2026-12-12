// One reprojected pick per pixel. Four strata of the tile each contribute
// a weighted reservoir to both the local proposal and the global hierarchy.
shared uvec2 feedbackPicks[64];
void feedbackPass(){
    ivec2 p=ivec2(gl_GlobalInvocationID.xy);
    uint lane=gl_LocalInvocationIndex;
    uvec2 pick=uvec2(0);
    if(haveHistory() && all(lessThan(p,imageSize(outputImage)))){
        CameraRay ray=visibleRay(p);
        ivec2 previous;
        float z;
        if(ray.hit && reproject(ray,previous,z) && compatibleTile(ray,previous/tileWidth(),z)>=0){
            uint source=pixelLight(previous);
            pick=uvec2(spatial[source],spatial[source+1u]);
        }
    }
    feedbackPicks[lane]=pick;
    barrier();
    if(lane>=4u)return;
    float mass=0.;
    uint selected=0u;
    uint at=tileLights(ivec2(gl_WorkGroupID.xy))+2u*lane;
    uint rng=hash(at^hash(camera.seed));
    for(uint i=lane;i<64u;i+=4u){
        uvec2 sampleData=feedbackPicks[i];
        if(sampleData.x==0u)continue;
        float energy=uintBitsToFloat(sampleData.y);
        if(isnan(energy) || isinf(energy) || energy<=0.)continue;
        // A single outlier must not absorb a tile's entire sampling budget.
        float score=energy/(energy+.25);
        mass+=score;
        if(sample01(rng)*mass<score)selected=sampleData.x;
    }
    spatial[at]=selected;
    spatial[at+1u]=floatBitsToUint(mass);
    if(selected==0u)return;
    // Limit each stratum's integer weight so the root cannot wrap even if
    // every screen tile chooses the same light.
    uint limit=0xffffffffu/(4u*feedbackTileCount());
    uint weight=clamp(uint(round(1024.*mass)),1u,limit);
    for(uint node=lightLeaf(selected-1u);node!=0u;node=material[node+7u])
        atomicAdd(spatial[nodeFeedback(node)],weight);
}
