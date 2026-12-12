// ReGIR uses a presampled endpoint reservoir at each cell/slot. The saved
// inverse density is in area measure, independent of the receiving BSDF.
uint gridIndex(vec3 point){
#ifdef PRISM_ONION
    vec3 v=point-camera.eyeFov.xyz;
    float r=length(v);
    if(r<1.e-6)return 0u;
    uint ring=uint(floor(log2(1.+r)*2.));
    if(ring>=16u)return 0xffffffffu;
    uint longitude=min(15u,uint(16.*skyLongitude(v)));
    uint latitude=min(15u,uint(clamp(8.+8.*v.y/r,0.,15.)));
    return (ring*16u+latitude)*16u+longitude;
#else
    ivec3 q=ivec3(floor(point*.25)-floor(camera.eyeFov.xyz*.25))+8;
    if(any(lessThan(q,ivec3(0)))||any(greaterThanEqual(q,ivec3(16))))return 0xffffffffu;
    return uint(q.x+16*(q.y+16*q.z));
#endif
}
vec3 gridPoint(uint cell){
    vec3 c=vec3(cell&15u,(cell>>4u)&15u,cell>>8u)+.5;
#ifdef PRISM_ONION
    float phi=twoPi*c.x/16.,y=c.y/8.-1.,r=sqrt(max(0.,1.-y*y));
    return camera.eyeFov.xyz+(exp2(c.z*.5)-1.)*vec3(r*cos(phi),y,r*sin(phi));
#else
    return 4.*(floor(camera.eyeFov.xyz*.25)+c-8.);
#endif
}
void buildGridSlot(uint slot){
    uint rng=hash(slot^hash(camera.seed)),at=GRID_START+slot*4u;
    vec3 center=gridPoint(slot/4u);
    uvec4 choice=uvec4(0);
    float sum=0.,target=1.;
    for(uint i=0u;i<8u;i++){
        EmitterPoint light;
        if(!sampleEmitterPoint(center,vec3(0),sobol(camera.seed*8u+i,slot),light))continue;
        vec3 delta=center-light.p;
        float d2=max(.01,dot(delta,delta));
        float importance=max(.01,dot(light.normal,delta)*inversesqrt(d2))*max(.001,resamplingTarget(light.radiance))/d2;
        float w=importance/light.areaPdf;
        sum+=w;
        if(sample01(rng)*sum<w){
            choice.xyz=uvec3(light.triangle,floatBitsToUint(light.bary));
            target=importance;
        }
    }
    choice.w=floatBitsToUint(sum/(8.*target));
    storeSpatial(at,choice);
}
#ifdef PASS_PREPARE
void preparePass(uint slot){
    uint stride=gl_NumWorkGroups.x*64u;
#ifdef PRISM_NEE_AT
    for(uint i=slot;i<FEEDBACK_NODES;i+=stride)spatial[FEEDBACK_ROOT+i]=0u;
#endif
#ifdef PRISM_NEURAL
    if(!haveHistory() && slot<64u)spatial[slot]=floatBitsToUint(float(hash(slot)>>8)/16777216.-.5);
#endif
    if(slot<WORLD_CELLS)carryWorld(slot);
    for(uint i=slot;i<DUPLICATION_SLOTS;i+=stride)
        spatial[DUPLICATE_START+uint(writeBank())*DUPLICATION_SLOTS+i]=0u;
#ifdef PRISM_GRID
    if(slot<GRID_SAMPLES && PRISM_EMITTER_WORD(3u)>0u)buildGridSlot(slot);
#endif
}
#endif
