vec3 combinedLighting(CameraRay ray,uint stream){
    PathWeight weight=initialWeight(stream);
    float distanceToSurface=ray.hit?distance(ray.origin,ray.surface.point):sceneRayLimit(ray.origin);
    uint fogRng=hash(stream^0xf23006cdu);
#ifdef PRISM_VOLUME
    const bool reuseFog=true;
#else
    const bool reuseFog=false;
#endif
    FogSegment fog=fogBetween(FogViewSegment(ray.origin,ray.direction,distanceToSurface),ray.frontierTau,
        ray.pixel,reuseFog,fogRng);
    if(!ray.hit)return fog.addedRadiance+fog.transmittance*escapedLight(weight,ray.origin,ray.direction,0.,true);
    vec3 transmission;
    vec3 atmosphereLight=aerialPerspective(ray.origin,ray.direction,distanceToSurface,transmission);
    Hit h=ray.surface;
    vec3 p=surfaceOrigin(h);
    RayCone cone=cameraCone();
    advanceCone(cone,distanceToSurface);
    Diffuse b=Diffuse(h.normal,-ray.direction,surfaceColor(h,ray.direction,cone),materialRoughness(h.id));
    vec3 emission=vec3(0);
    if(h.triangle<PRISM_MESH_WORD(2u) && dot(h.geometricNormal,-ray.direction)>0.)
        emission=contribution(weight,prismEmittedRadiance(h.id,h.uv));
    ivec2 sources=sourceTiles(ray);
#ifdef PRISM_SMS
    vec3 local=resampleDistantSurface(ray,b,weight,sources,stream);
#else
    uint diskRng=hash(stream^0x7732a91u),sky=hash(stream^0xb34379u);
    vec3 direction=sampleCelestialDisk(diskRng),wi;
    vec3 diskLight=distantLight(p,direction,true,diskRng,wi);
    vec3 local=illuminate(weight,b,wi,diskLight);
    local+=skyEstimate(weight,p,b,true,sky);
#endif
    local+=resampledLighting(ray,b,sources,stream);
#ifdef PRISM_SSS
    float radius=scatterRadius(h.id);
    if(radius>0.){
        float amount=scatterFraction(h.id);
        vec3 diffuse=resampleSubsurface(ray,sources,hash(stream^0xb5d80d45u),radius);
        local=mix(local,diffuse,amount);
    }
#endif
    return fog.addedRadiance+fog.transmittance*(atmosphereLight+transmission*(emission+local));
}

vec3 renderCombined(CameraRay pinhole,uint pixelSeed,uint samples){
#ifdef PRISM_NEE_AT
    recordLight(pinhole.pixel,0u,0.);
#endif
#ifdef PRISM_WAVE
    Budget budget=waveBudget(pinhole);
#else
    Budget budget=pixelBudget(pinhole);
#endif
    vec3 result=budget.previous;
    if(budget.shade){
        uint index=(camera.seed-1u)*samples;
        uint seed=hash(pixelSeed^hash(index));
        float correction;
#ifdef PRISM_WAVE
        CameraRay selected=waveCamera(pinhole,correction);
#else
        uvec2 coordinates;
        CameraRay selected=resampleCamera(pinhole,hash(seed^0x6f323b4u),correction,coordinates);
#endif
        result=combinedLighting(selected,seed)*correction;
        for(uint i=1u;i<samples;i++){
            uint stream=hash(pixelSeed^hash(index+i));
            vec2 film=sobol(index+i,pixelSeed^0x31bc729du).xy;
#ifdef PRISM_AREA
            CameraRay extra=lensRay(pinhole.pixel,film,sobol(index+i,pixelSeed^0xd34579aau).xy);
#else
            CameraRay extra=cameraSegment(pinhole.pixel,cameraDirection(pinhole.pixel,film));
#endif
            result+=independentCameraSample(extra,stream,index+i,pixelSeed);
        }
        result/=float(samples);
    }
    storeColor(pinhole,budget,result);
    return result;
}
