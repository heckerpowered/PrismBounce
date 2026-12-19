// Generate a primary direct sample and the first BSDF edge of each tile.
// An endpoint shift A -> B is tested here once. The two leaders use that
// result for both A's canonical weight and B's incoming candidate.
void spatialPass(){
    ivec2 tile=ivec2(gl_GlobalInvocationID.xy);
    if(any(greaterThanEqual(tile,tileCount())))return;
    ivec2 pixel=tile*tileWidth();
    CameraRay ray=visibleRay(pixel);
    // Both producer and readers check the freshly published surface key.
    if(!ray.hit || independentReceiver(ray))return;
    int at=spatialRecord(tile);
    vec3 p=surfaceOrigin(ray.surface);
    RayCone cone=cameraCone();
    advanceCone(cone,distance(ray.origin,ray.surface.point));
    SurfaceBsdf b=surfaceBsdf(ray.surface,ray.direction,cone);
    uint receiver=receiverSupport(b);
    uint stream=primaryStream(pixel);
    uvec2 lightSeeds=uvec2(hash(stream^0x9f4dff5u),stream);
    DirectReservoir direct;
    vec3 light=directStratum(p,b,lightSeeds,direct);
    historyRecords[at+CURRENT_DI]=encodeDirect(direct);
    historyRecords[at+CURRENT_LIGHT]=floatBitsToUint(vec4(direct.estimate,direct.target));

    uvec2 seeds=legSeeds(indirectSeed(stream));
    vec3 wi=continuationSample(p,b,unitSquare16(seeds.x));
    float pdf=continuationPdf(p,b,wi);
    bool valid=pdf>1.e-9 && dot(wi,b.n)>0.;
    Hit hit;
    bool found=valid && trace(p,wi,sceneRayLimit(p),hit);
    uvec4 endpoint=uvec4(0);
    bool sharedEdge=false;
    if(found){
        endpoint=uvec4(floatBitsToUint(hit.bary),encodeNormal(hit.normal),hit.triangle+1u);
#if defined(PRISM_GI) && !defined(PRISM_AREA)
        if(hit.id!=0xffffffffu && !opticalBoundary(hit) && spatialPartner(ray)>=0){
            CameraRay other=visibleRay(pairedTile(tile)*tileWidth());
            vec3 q=surfaceOrigin(other.surface);
            RayCone otherCone=cameraCone();
            advanceCone(otherCone,distance(other.origin,other.surface.point));
            SurfaceBsdf neighbor=surfaceBsdf(other.surface,other.direction,otherCone);
            float diameter=cameraCone().spread*max(distance(p,ray.origin),distance(q,other.origin));
            sharedEdge=reconnectible(p,receiver,hit.point,hit.normal,diameter,knownVisible) &&
                       reconnectible(q,receiverSupport(neighbor),hit.point,hit.normal,diameter,cameraRay);
        }
#endif
    }
    historyRecords[at+CURRENT_END]=endpoint;
    historyRecords[at+CURRENT_PREFIX]=uvec4(receiver,floatBitsToUint(pdf),seeds);
    historyRecords[at+CURRENT_META]=uvec4(direct.planes,uint(direct.count),uint(sharedEdge));

    // Resample in primary sample space using an inexpensive suffix proxy.
    // Both tags retain support. At the receiver the selected path is evaluated
    // in full, including all visibility, fog, glass and wavelength sampling.
    bool emitter=false;
    float probability=1.;
#ifdef PRISM_JOINT_PT
    if(PRISM_EMITTER_WORD(3u)>0u){
        vec3 incident=found?hit.surface.albedo*.25:airSky(wi)*camera.skyScale;
        if(found && hit.id!=0xffffffffu && dot(hit.geometricNormal,-wi)>0.)
            incident+=prismEmittedRadiance(hit.id,hit.uv);
        float a=indirectTarget(light);
        float g=valid?indirectTarget(reflected(b,wi)*incident/pdf):1.e-6;
        float pick=mix(.5,a/(a+g),.8);
        uint rng=hash(stream^0x8d71c20bu);
        emitter=sample01(rng)<pick;
        probability=emitter?pick:1.-pick;
    }
#endif
    uint meta=(emitter?DIRECT_PATH:0u)|(2u<<24u)|birthTile(pixel);
    historyRecords[at+CURRENT_PT]=uvec4(emitter?lightSeeds:seeds,floatBitsToUint(1./probability),meta);
}
