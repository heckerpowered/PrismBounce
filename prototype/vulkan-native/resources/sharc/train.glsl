// One longer independent training path per 5x5 block. Never query a value
// being accumulated. The resolve dispatch is the only writer to resolved data.
void main(){
    ivec2 tile=ivec2(gl_GlobalInvocationID.xy),size=imageSize(outputImage);
    uint rng=hash(uint(tile.x+tile.y*((size.x+4)/5))^hash(camera.seed));
    int x=int(5.*sample01(rng)),y=int(5.*sample01(rng));
    ivec2 pixel=5*tile+ivec2(x,y);
    if(any(greaterThanEqual(pixel,size)))return;
    float sx=sample01(rng),sy=sample01(rng);
    vec2 uv=2.*(vec2(pixel)+vec2(sx,sy))/vec2(size)-1.;
    vec3 direction=normalize(camera.forwardAspect.xyz+camera.eyeFov.w*
        (uv.x*camera.forwardAspect.w*camera.right.xyz+uv.y*camera.up.xyz));
    Hit primary;
    if(!trace(camera.eyeFov.xyz,direction,sceneRayLimit(camera.eyeFov.xyz),primary))return;
#ifdef PRISM_MEDIA
    // The cache key carries neither a direction nor an enclosing medium.
    if(opticalBoundary(primary) || cameraLayers(camera.eyeFov.xyz).x!=0u)return;
#endif
    vec3 p=surfaceOrigin(primary);
    Diffuse first=Diffuse(primary.normal,-direction,primary.surface.albedo*.86,materialRoughness(primary.id));
    direction=sampleDiffuse(first,sobol(rng,0xf109ca31u).xy);

    SharcParameters params=prismSharcParameters();
    SharcState state;
    SharcInit(state);
    RayCone cone=cameraCone();
    advanceCone(cone,length(p-camera.eyeFov.xyz));
    scatterCone(cone,first.roughness);
    Hit h;
    if(!trace(p,direction,sceneRayLimit(p),h) || !prismSharcEligible(params,h,p))return;
    for(int depth=0;depth<5;depth++){
        bool cacheable=prismSharcEligible(params,h,p);
        bool continuation=depth<4 && cacheable;
        advanceCone(cone,distance(p,h.point));
        Diffuse bsdf=Diffuse(h.normal,-direction,surfaceColor(h,direction,cone),materialRoughness(h.id));
        p=surfaceOrigin(h);
        PathWeight unit=initialWeight(rng);
        vec3 light=diskEstimate(unit,p,bsdf,continuation,rng);
        light+=skyEstimate(unit,p,bsdf,continuation,rng);
        EmitterPoint emitter;
        if(sampleEmitter(p,h.normal,sobol(rng,0x1bd5fc9au),emitter))
            light+=estimateEmitter(initialWeight(rng),p,bsdf,emitter,hash(rng^0x466ffb9u),continuation,1.);
        if(!cacheable){
            SharcUpdateMiss(params,state,light);
            return;
        }

        // Vertex radiance includes in-scattering on its outgoing segment.
        // Only attenuated throughput is propagated to the next cache cell.
        Hit next;
        vec3 beta=vec3(0);
        bool found=false;
        if(continuation){
            direction=sampleDiffuse(bsdf,sobol(rng,0x397ad179u).xy);
            float pdf=diffusePdf(bsdf,direction);
            if(pdf>0.){
                beta=reflected(bsdf,direction)/pdf;
                found=trace(p,direction,sceneRayLimit(p),next);
#ifdef PRISM_MEDIA
                if(found && opticalBoundary(next)){
                    RayCone tailCone=cone;
                    scatterCone(tailCone,bsdf.roughness);
                    CameraRay ray=CameraRay(pixel,direction,true,next,0.,p);
                    uint seed=hash(rng^0xb484146du);
                    PathState tail=traceFrom(ray,false,seed,seed,0xf109ca31u,1,h.normal,pdf,tailCone,initialWeight(seed));
                    light+=beta*tail.radiance;
                    SharcUpdateHit(params,state,SharcHitData(h.point,h.normal),light,0.);
                    return;
                }
#endif
                float extent=found?distance(p,next.point):sceneRayLimit(p);
                FogSegment air=fogBetween(FogViewSegment(p,direction,extent),0.,pixel,false,rng);
                light+=beta*air.addedRadiance;
                beta*=air.transmittance;
                if(!found){
                    light+=beta*escapedLight(initialWeight(rng),p,direction,pdf,false);
                    light+=beta*escapedDisk(initialWeight(rng),p,direction,pdf);
                }else{
                    vec3 planet;
                    light+=beta*aerialPerspective(p,direction,extent,planet);
                    beta*=planet;
                    float cosLight=dot(next.geometricNormal,-direction);
                    if(next.triangle<PRISM_MESH_WORD(2u) && cosLight>0.){
                        vec3 le=prismEmittedRadiance(next.id,next.uv);
                        if(any(greaterThan(le,vec3(0))) && !crossesGlass(p,direction,extent)){
                            float density=lightAreaPdf(next.triangle,next.uv,next.point,p,h.normal)*extent*extent/cosLight;
                            light+=beta*le*prismEmitterPowerWeight(pdf,density);
                        }
                    }
                }
            }
        }
        if(!SharcUpdateHit(params,state,SharcHitData(h.point,h.normal),light,0.))return;
        if(!found)return;
        SharcSetThroughput(state,beta);
        scatterCone(cone,bsdf.roughness);
        h=next;
    }
}
