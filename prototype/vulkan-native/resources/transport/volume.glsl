// Reproject the optical median, not the surface at the end of a long ray.
// Source selection is independent of the random sample in the reservoir.
int visibleVolumeTile(ivec2 tile,float depth){
    if(any(lessThan(tile,ivec2(0))) || any(greaterThanEqual(tile,tileCount())))return -1;
    int src=tileRecord(tile,1-writeBank());
    uvec4 surface=historyRecords[src];
    if(surface.w==0u)return -1;
    if(surface.x!=0u && uintBitsToFloat(surface.z)+max(.1,.02*depth)<depth)return -1;
    return src;
}
ivec2 volumeSources(FogViewSegment view,ivec2 pixel,float interaction){
    if(!haveHistory() || interaction<=0.)return ivec2(-1);
#ifdef PRISM_GRADIENT
    uvec4 gradient=historyRecords[destination(pixel)+GRADIENT_SLOT];
    if(gradient.w!=0u && uintBitsToFloat(gradient.z)>.5)return ivec2(-1);
#endif
    ivec2 previous;
    float depth;
    if(!projectHistory(interactionPoint(view,interaction,.5),false,previous,depth))return ivec2(-1);
    ivec2 tile=previous/tileWidth();
    return ivec2(visibleVolumeTile(tile,depth),visibleVolumeTile(pairedTile(tile),depth));
}

// One fresh disk draw and one sky draw form a complete stratified estimate.
// A replay keeps the random variables, including the medium distance, portal
// choice and specular seed, but evaluates their mapping at the new receiver.
vec3 resampleDistantFog(FogViewSegment view,ivec2 pixel,float interaction,ivec2 sources,inout uint rng){
    vec3 selected=vec3(0);
    float total=0.,selectedTarget=1.,groups=1.;
    uvec4 record=uvec4(0);
    uint stream=hash(rng^0x61becc23u);
    for(int i=0;i<4;i++){
        bool fromDisk=i==0;
        uint seed=hash(stream^uint(i)),age=0u;
        float inverse=1.;
        if(i>=2){
            int source=sources[i-2];
            if(source<0)continue;
            uvec4 prior=historyRecords[source+FOG_ENV_SLOT];
            if(prior.z==0u || prior.w>=6u)continue;
            seed=prior.x;
            fromDisk=prior.y!=0u;
            inverse=uintBitsToFloat(prior.z);
            age=prior.w+1u;
            groups+=1.;
        }
        uint state=seed;
        vec3 probe=interactionPoint(view,interaction,sample01(state));
        vec3 estimate=fromDisk?fogDiskLighting(probe,view.direction,state):fogSkylight(probe,view.direction,state);
        float target=max(1.e-6,dot(estimate,vec3(.2126,.7152,.0722)));
        float weight=inverse*target;
        if(isnan(weight) || isinf(weight))continue;
        total+=weight;
        if(sample01(rng)*total<weight){
            selected=estimate;
            selectedTarget=target;
            record=uvec4(seed,uint(fromDisk),0u,age);
        }
    }
    float correction=total/(groups*selectedTarget);
    record.z=floatBitsToUint(correction);
    if(tileLeader(pixel))historyRecords[destination(pixel)+FOG_ENV_SLOT]=record;
    return selected*correction;
}
