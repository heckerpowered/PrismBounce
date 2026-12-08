// Include after native BVH, phase/medium, and prism_emitters.glsl definitions.
// Every emitter is visible via normal primary/secondary rays, independent of
// proposal support. Supply one RNG sample per dimension; no hidden RNG here.
struct PrismEmissionPathState {vec3 previousPoint; float previousBsdfPdf; bool previousDelta;};
vec3 prismEmissionHit(PrismEmissionPathState previous, bool primaryRay, vec3 hitPosition,
    uint triangleId, uint materialId, vec2 uv, vec3 unflippedGeometricNormal, vec3 rayDirection) {
    float cosLight=dot(unflippedGeometricNormal,-rayDirection);
    if(cosLight<=0.)return vec3(0);
    vec3 le=prismEmittedRadiance(materialId,uv);
    if(primaryRay||previous.previousDelta)return le;
    vec3 offset=hitPosition-previous.previousPoint;
    float pLight=prismEmitterHitPdf(triangleId,dot(offset,offset),cosLight);
    return le*prismEmitterPowerWeight(previous.previousBsdfPdf,pLight);
}
// Hook direct emitter NEE only at a non-delta vertex that also samples a
// next BSDF segment. For this diffuse prototype, the conditional BSDF is
// cosine-weighted; the stored PDF includes any BSDF-selection probability.
vec3 prismEmissionNee(vec3 position,vec3 normal,vec3 albedo,vec3 uniforms,bool canContinue) {
    return canContinue?prismEstimateDiffuseDirect(position,normal,albedo,uniforms):vec3(0);
}
