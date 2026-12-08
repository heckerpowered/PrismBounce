// PBE1 supplemental table, one-sided emitting native model triangles.
#ifndef PRISM_EMITTER_WORD
#error PRISM_EMITTER_WORD must index the PBE1 storage buffer
#endif
// Must trace the same world BVH/alpha policy as camera rays. Stop before the emitting surface.
bool prismEmitterOccluded(vec3 origin, vec3 direction, float maxDistance);
float prismEmitterF(uint n){ return uintBitsToFloat(PRISM_EMITTER_WORD(n)); }
vec3 prismEmittedRadiance(uint materialId,vec2 uv) {
    uint m=8u+4u*materialId;
    if(PRISM_EMITTER_WORD(m+3u)==0u)return vec3(0);
    uvec2 size=uvec2(PRISM_EMITTER_WORD(m),PRISM_EMITTER_WORD(m+1u));
    uvec2 pixel=min(uvec2(clamp(uv,vec2(0),vec2(1))*vec2(size)),size-1u);
    uint off=PRISM_EMITTER_WORD(4u)+4u*(PRISM_EMITTER_WORD(m+2u)+pixel.x+pixel.y*size.x);
    return vec3(prismEmitterF(off),prismEmitterF(off+1u),prismEmitterF(off+2u));
}
float prismEmitterPowerWeight(float p,float q){
    float scale=max(p,q);
    if(scale==0.)return 0.;
    vec2 v=vec2(p,q)/scale;
    return v.x*v.x/dot(v,v);
}
float prismEmitterHitPdf(uint tri,float distanceSquared,float cosLight){
    uint reverseStart=8u+4u*(PRISM_EMITTER_WORD(1u)+PRISM_EMITTER_WORD(3u));
    return cosLight>0.?prismEmitterF(reverseStart+tri)*distanceSquared/cosLight:0.;
}
vec3 prismEstimateDiffuseDirect(vec3 p,vec3 normal,vec3 albedo,vec3 randoms){
    uint count=PRISM_EMITTER_WORD(3u);
    if(count==0u)return vec3(0);
    uint base=8u+4u*PRISM_EMITTER_WORD(1u);
    uint lower=0u,upper=count;
    while(lower<upper){
        uint mid=(lower+upper)>>1;
        if(randoms.x<prismEmitterF(base+4u*mid+1u))upper=mid;
        else lower=mid+1u;
    }
    uint record=base+4u*min(lower,count-1u);
    uint triangle=PRISM_EMITTER_WORD(record);
    uint i=4u+10u*PRISM_MESH_WORD(1u)+16u*triangle;
    vec3 a=prismReadMeshVec3(i), b=prismReadMeshVec3(i+3u), c=prismReadMeshVec3(i+6u);
    vec3 n=normalize(cross(b-a,c-a));
    float r=sqrt(randoms.y);
    vec3 w=vec3(1.-r,r*(1.-randoms.z),r*randoms.z);
    vec3 offset=a*w.x+b*w.y+c*w.z-p;
    float d2=dot(offset,offset);
    if(d2<=1e-10)return vec3(0);
    float d=sqrt(d2);
    vec3 wi=offset/d;
    float cosLight=dot(n,-wi),cosReceiver=dot(normal,wi);
    if(cosLight<=0.||cosReceiver<=0.)return vec3(0);
    vec2 uv=w.x*prismReadMeshVec2(i+9u)+w.y*prismReadMeshVec2(i+11u)+w.z*prismReadMeshVec2(i+13u);
    vec3 le=prismEmittedRadiance(PRISM_MESH_WORD(i+15u),uv);
    if(!any(greaterThan(le,vec3(0))))return vec3(0);
    float pLight=prismEmitterF(record+2u)*d2/cosLight, pBsdf=cosReceiver*.318309886;
    if(pLight<=0.||prismEmitterOccluded(p+normal*.0002,wi,d-.0005))return vec3(0);
    return le*albedo*(pBsdf/pLight)*prismEmitterPowerWeight(pLight,pBsdf);
}
