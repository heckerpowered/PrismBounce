// Six signed-axis RGB averages and a regression for the residual. The
// published model is immutable for one dispatch. Only the winner of the
// world-cell claim may train the other bank for the following frame.
struct IncidentCube {
    mat3 positive,negative;
};
vec4 incidentAxis(uint base,uint i){
    uint at=base+RADIANCE_SLOT+2u*i;
    return vec4(unpackHalf2x16(spatial[at]),unpackHalf2x16(spatial[at+1u]));
}
vec3 predictedAxis(uint base,uint i){
    vec4 v=incidentAxis(base,i);
    // Pull poorly observed directions toward zero, including new cells.
    return v.rgb*(v.w/(v.w+.5));
}
IncidentCube readIncidentCube(uint base){
    mat3 positive=mat3(predictedAxis(base,0u),predictedAxis(base,1u),predictedAxis(base,2u));
    mat3 negative=mat3(predictedAxis(base,3u),predictedAxis(base,4u),predictedAxis(base,5u));
    return IncidentCube(positive,negative);
}
vec3 coarseSample(IncidentCube cube,SurfaceBsdf b,vec3 wi,float pdf){
    if(pdf<=1.e-9 || dot(wi,b.n)<=0.)return vec3(0);
    vec3 pos=max(wi,vec3(0)),neg=min(wi,vec3(0));
    vec3 incoming=cube.positive*(pos*pos)+cube.negative*(neg*neg);
    return incoming*reflected(b,wi)/pdf;
}

void trainIncidentCube(uint dst,uint src,SurfaceBsdf b,vec3 direction,float pdf,vec3 value,
                       vec4 moments,float coarse,float full){
    float decay=src==0u?0.:exp2(-float(camera.seed-spatial[src+2u])/16.);
    vec3 response=reflected(b,direction);
    vec3 radiance=value*pdf/max(response,vec3(.0001));
    bool valid=pdf>1.e-9 && dot(b.n,direction)>0. &&
               !any(isnan(radiance)) && !any(isinf(radiance));
    radiance=valid?clamp(radiance,vec3(0),vec3(65504)):vec3(0);
    for(uint i=0u;i<6u;i++){
        vec4 axis=src==0u?vec4(0):incidentAxis(src,i);
        float d=direction[i%3u]*(i<3u?1.:-1.);
        float weight=valid && d>0.?d*d:0.;
        float total=axis.w*decay+weight;
        vec3 mean=mix(axis.rgb,radiance,weight/max(total,1.e-8));
        uint at=dst+RADIANCE_SLOT+2u*i;
        spatial[at]=packHalf2x16(mean.rg);
        spatial[at+1u]=packHalf2x16(vec2(mean.b,total));
    }
    // Outliers are limited for training alone, never for the full sample.
    if(!isnan(full) && !isinf(full) && !isnan(coarse) && !isinf(coarse)){
        float x=clamp(coarse,0.,32.),y=clamp(full,0.,32.);
        moments=mix(moments,vec4(x,y,x*x,x*y),.125);
    }
    storeSpatial(dst+RADIANCE_SLOT+12u,floatBitsToUint(moments));
}

// Estimate E[F] as E[F - a G] + a E[G]. The paired term follows the
// actual BSDF/guide proposal. The independent, inexpensive integral uses
// cosine samples. Both evaluate exactly the same G from the previous bank.
vec3 twoLevelCorrection(uint src,uint dst,SurfaceBsdf b,vec3 direction,float pdf,vec3 value,
                        vec3 full,uint seed){
    vec4 moments=vec4(0);
    IncidentCube cube;
    vec3 paired=vec3(0);
    if(src!=0u){
        cube=readIncidentCube(src);
        paired=coarseSample(cube,b,direction,pdf);
        moments=uintBitsToFloat(loadSpatial(src+RADIANCE_SLOT+12u));
    }
    if(dst!=0u)
        trainIncidentCube(dst,src,b,direction,pdf,value,moments,pathTarget(paired),pathTarget(full));
    if(src==0u)return vec3(0);
    float variance=max(0.,moments.z-moments.x*moments.x);
    float covariance=moments.w-moments.x*moments.y;
    float gain=clamp(covariance/(variance+.0001),0.,1.);
    if(gain<=0.)return vec3(0);
    vec3 mean=vec3(0);
    for(uint i=0u;i<8u;i++){
        vec3 wi=cosineRay(b.n,sobol(i,seed).xy);
        mean+=coarseSample(cube,b,wi,dot(b.n,wi)*invPi);
    }
    return gain*(mean*.125-paired);
}
