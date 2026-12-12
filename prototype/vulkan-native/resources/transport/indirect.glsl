// Primary-sample-space prefix (two 16-bit coordinates) and an independent
// suffix seed. The resulting 16-byte PT record also contains the inverse
// selection weight and bounded age/count. GI geometry uses separate records.
struct Indirect {
    uvec2 seeds;
    vec3 value,direction,endpoint,normal;
    float pdf;
    uint triangle;
    vec2 bary;
    vec3 incident;
};
struct IndirectReservoir {
    Indirect selected;
    float total,target,mass;
    uint age;
};
vec2 prefixDraw(uint packedUV){
    return (vec2(packedUV&65535u,packedUV>>16u)+.5)/65536.;
}
float indirectTarget(vec3 c){return max(1.e-6,pathTarget(abs(c)));}
uvec4 packedPath(IndirectReservoir r){
    return uvec4(r.selected.seeds,floatBitsToUint(r.total/(r.mass*r.target)),(r.age<<16u)|min(8u,uint(r.mass)));
}
uint lineage(uvec2 seeds){return hash(seeds.x^hash(seeds.y));}

uvec2 legSeeds(uint seed){
    return uvec2(hash(seed^0xe51cba97u),hash(seed^0x843fabd1u));
}
uint indirectSeed(uint stream){return hash(stream^0x194abd21u);}

PathState initialPath(CameraRay ray,Diffuse b,uvec2 seeds,vec3 wi,float pdf){
    vec3 p=surfaceOrigin(ray.surface);
    RayCone cone=cameraCone();
    advanceCone(cone,length(p-ray.origin));
    scatterCone(cone,b.roughness);
    PathWeight weight=initialWeight(seeds.y);
    scatterWeight(weight,b,wi);
    weight.beta/=pdf;
    return PathState(p,wi,b.n,pdf,cone,weight,vec3(0),vec3(0),vec3(0));
}
#ifdef PRISM_WAVE
Indirect queuedLeg(CameraRay ray,Diffuse b,uvec2 seeds);
#endif
vec3 reflectedIncident(vec3 value,vec3 added,vec3 beta){
#if defined(PRISM_GI) && !defined(PRISM_SPECTRAL)
    if(all(greaterThan(beta,vec3(1.e-5)))){
        vec3 incident=(value-added)/beta;
        if(all(lessThan(abs(incident),vec3(65504))))return max(incident,vec3(0));
    }
#endif
    return vec3(-1);
}

Indirect evaluateLeg(CameraRay ray,Diffuse b,uvec2 seeds,vec3 wi,float pdf,bool hit,Hit next,vec3 incident){
    vec3 p=surfaceOrigin(ray.surface);
    Indirect leg=Indirect(seeds,vec3(0),wi,vec3(0),vec3(0),pdf,0u,vec2(0),vec3(-1));
    if(pdf<=1.e-9 || dot(wi,b.n)<=0.)return leg;
    if(hit){
        leg.endpoint=next.point;
        leg.normal=next.normal;
        leg.triangle=next.triangle+1u;
        leg.bary=next.bary;
    }
    PathState state=initialPath(ray,b,seeds,wi,pdf);
    CameraRay continuation=CameraRay(ray.pixel,wi,hit,next,0.,p);
#if defined(PRISM_GI) && !defined(PRISM_SPECTRAL)
    if(hit && incident.x>=0.){
        integrateSegment(state,continuation,distance(p,next.point),false,1,hash(seeds.y+0x9e3779b9u));
        leg.value=state.radiance+state.throughput.beta.rgb*incident;
        leg.incident=incident;
        return leg;
    }
#endif
    state=traceFrom(continuation,false,seeds.y,seeds.y,0x86fa14b3u,1,b.n,pdf,state.cone,state.throughput);
    leg.value=state.radiance;
    leg.incident=reflectedIncident(leg.value,state.segmentRadiance,state.segmentWeight);
    return leg;
}

Indirect sampleLeg(CameraRay ray,Diffuse b,uvec2 seeds,vec3 wi){
    vec3 p=surfaceOrigin(ray.surface);
    float pdf=continuationPdf(p,b,wi);
    Hit next;
    bool hit=pdf>1.e-9 && dot(wi,b.n)>0. && trace(p,wi,sceneRayLimit(p),next);
    return evaluateLeg(ray,b,seeds,wi,pdf,hit,next,vec3(-1));
}

// Conditional candidates have the same prefix and therefore the same first
// intersection. Only the new suffix and its wavelength packet are replayed.
Indirect replaySuffix(CameraRay ray,Diffuse b,Indirect prefix,uint suffix){
    uvec2 seeds=uvec2(prefix.seeds.x,suffix);
    if(prefix.triangle==0xffffffffu)return sampleLeg(ray,b,seeds,prefix.direction);
    Hit h;
    if(prefix.triangle!=0u)h=decodeTriangle(prefix.triangle-1u,prefix.bary,prefix.direction);
    return evaluateLeg(ray,b,seeds,prefix.direction,prefix.pdf,prefix.triangle!=0u,h,vec3(-1));
}
Indirect replayLeg(CameraRay ray,Diffuse b,uvec2 seeds){
    return sampleLeg(ray,b,seeds,continuationSample(surfaceOrigin(ray.surface),b,prefixDraw(seeds.x)));
}
IndirectReservoir initialLeg(Indirect leg){
    float target=indirectTarget(leg.value);
    return IndirectReservoir(leg,target,target,1.,0u);
}
void mergeLeg(inout IndirectReservoir r,Indirect candidate,float correction,float mass,uint age,inout uint rng){
    float target=indirectTarget(candidate.value);
    float weight=target*correction*mass;
    if(weight<0. || isnan(weight) || isinf(weight))return;
    r.total+=weight;
    r.mass+=mass;
    if(sample01(rng)*r.total<weight){
        r.target=target;
        r.selected=candidate;
        r.age=age;
    }
}
vec3 finishLeg(IndirectReservoir r){return r.selected.value*(r.total/(r.mass*r.target));}

void mergeReplayLeg(inout IndirectReservoir r,CameraRay ray,Diffuse b,uvec4 record,
                    bool suffixOnly,Indirect prefix,inout uint rng){
    if(record.z==0u || (record.w>>16u)>=7u)return;
    uint copies=suffixOnly?1u:spatial[duplicateAddress(lineage(record.xy),1-writeBank())];
    float mass=float(min(4u,record.w&65535u))/float(max(1u,copies));
    Indirect candidate=suffixOnly?replaySuffix(ray,b,prefix,record.y):replayLeg(ray,b,record.xy);
    mergeLeg(r,candidate,uintBitsToFloat(record.z),mass,1u+(record.w>>16u),rng);
}

void mutatePath(inout IndirectReservoir r,CameraRay ray,Diffuse b,inout uint rng){
#ifdef PRISM_MCMC
    // Symmetric random walk on the film-independent prefix torus or an
    // independent suffix replacement. Holding the total fixed adjusts W by
    // target(old)/target(new) upon acceptance.
    uvec2 proposal=r.selected.seeds;
    if(sample01(rng)<.75){
        uint delta=hash(rng^0xfca112u);
        ivec2 stepSize=ivec2(int(delta&4095u),int((delta>>12u)&4095u))-2048;
        if(sample01(rng)<.5)stepSize=-stepSize;
        uvec2 uv=(uvec2(proposal.x,proposal.x>>16u)+uvec2(stepSize))&65535u;
        proposal.x=uv.x|(uv.y<<16u);
    }else proposal.y=hash(rng^0xc08712adu);
    Indirect next=replayLeg(ray,b,proposal);
    float target=indirectTarget(next.value);
    if(sample01(rng)*r.target<target){
        r.selected=next;
        r.target=target;
    }
#endif
}

// Project one solid-angle sample onto the other receiver. Reject grazing,
// overly concentrated or subpixel footprints symmetrically in both directions.
bool reconnectible(vec3 origin,vec3 n,vec3 endpoint,vec3 endpointNormal,float footprint,bool checkVisibility){
    vec3 d=endpoint-origin;
    float d2=dot(d,d);
    if(d2<1.e-8)return false;
    vec3 wi=d*inversesqrt(d2);
    if(dot(wi,n)<.02 || -dot(wi,endpointNormal)<.02)return false;
    if(d2<footprint*footprint)return false;
    if(!checkVisibility)return true;
    vec3 delta=offsetPlane(endpoint,endpointNormal,1.)-origin;
    return !traceOccluded(origin,normalize(delta),0.,length(delta),cameraRay);
}
float areaJacobian(vec3 start,vec3 endpoint,vec3 n){
    vec3 d=endpoint-start;
    float d2=max(1.e-12,dot(d,d));
    return abs(dot(n,d))/(d2*sqrt(d2));
}

vec3 resampleGI(CameraRay ray,Diffuse b,Indirect fresh,ivec2 sources,inout uint rng){
    vec3 origin=surfaceOrigin(ray.surface);
    float footprint=cameraCone().spread*distance(origin,ray.origin);
    IndirectReservoir result=initialLeg(fresh);
    float canonical=1.,groups=1.;
    for(int i=0;i<2;i++){
        if(sources[i]<0)continue;
        int src=sources[i]+GI_SLOT;
        vec4 oldOrigin=uintBitsToFloat(historyRecords[sources[i]+PT_SLOT+1]);
        uvec4 endpoint=historyRecords[src],secondary=historyRecords[src+1];
        uvec4 meta=historyRecords[src+2];
        vec3 oldNormal=decodeNormal(secondary.x);
        if(meta.x==0u || meta.y>=6u)continue;
        // Pairwise balance. The canonical proposal owns exclusive support.
        float minDiameter=max(footprint,oldOrigin.w);
        // The captured scene is static. The edge on which each endpoint
        // was originally selected already passed a visibility test.
        bool sharedPath=fresh.triangle-1u<PRISM_MESH_WORD(2u) &&
            reconnectible(origin,b.n,fresh.endpoint,fresh.normal,minDiameter,false) &&
            reconnectible(oldOrigin.xyz,oldNormal,fresh.endpoint,fresh.normal,minDiameter,true);
        groups+=1.;
        canonical+=sharedPath?.5:1.;
        if(endpoint.w-1u>=PRISM_MESH_WORD(2u))continue;
        vec2 bary=uintBitsToFloat(endpoint.xy);
        vec3 point=trianglePoint(endpoint.w-1u,bary),normal=decodeNormal(endpoint.z);
        if(!reconnectible(origin,b.n,point,normal,minDiameter,true) ||
           !reconnectible(oldOrigin.xyz,oldNormal,point,normal,minDiameter,false))continue;
        vec3 wi=normalize(point-origin);
        Hit hit=decodeTriangle(endpoint.w-1u,bary,wi);
        if(!prismAcceptOpaqueOrCutout(hit.id,hit.uv,hit.triangle,bary))continue;
        vec3 incident=vec3(-1);
#ifndef PRISM_SPECTRAL
        // Lambertian radiance is view independent. For EON, keep only close
        // directions and refresh frequently. Re-evaluate all emissive MIS.
        vec4 cached=vec4(unpackHalf2x16(meta.z),unpackHalf2x16(meta.w));
        float alignment=dot(wi,normalize(point-oldOrigin.xyz));
        bool compatible=materialRoughness(hit.id)==0. || (alignment>.995 && meta.y<2u);
        if(cached.w>0. && compatible && PRISM_EMITTER_WORD(11u+4u*hit.id)==0u)incident=cached.rgb;
#endif
        Indirect shifted=evaluateLeg(ray,b,secondary.zw,wi,continuationPdf(origin,b,wi),true,hit,incident);
        float sourcePdf=uintBitsToFloat(secondary.y);
        float jacobian=areaJacobian(origin,point,normal)/max(1.e-20,areaJacobian(oldOrigin.xyz,point,normal));
        float correction=uintBitsToFloat(meta.x)*jacobian*shifted.pdf/max(1.e-15,sourcePdf);
        mergeLeg(result,shifted,correction,.5,1u+meta.y,rng);
    }
    if(canonical>1.)mergeLeg(result,fresh,1.,canonical-1.,0u,rng);
    result.mass=groups;
    if(tileLeader(ray.pixel)){
        int at=destination(ray.pixel)+GI_SLOT;
        Indirect chosen=result.selected;
        historyRecords[at]=uvec4(floatBitsToUint(chosen.bary),encodeNormal(chosen.normal),chosen.triangle);
        historyRecords[at+1]=uvec4(encodeNormal(b.n),floatBitsToUint(chosen.pdf),chosen.seeds);
        historyRecords[at+2]=uvec4(floatBitsToUint(result.total/(result.mass*result.target)),result.age,
            packHalf2x16(chosen.incident.xy),packHalf2x16(vec2(chosen.incident.z,float(chosen.incident.x>=0.))));
    }
    return finishLeg(result);
}

// Cheap control variate. Evaluate exactly the same direction for the paired
// residual and estimate its mean with a separate set of lower-cost draws.
vec3 coarseIncident(vec3 p,Diffuse b,vec3 wi){
    float pdf=continuationPdf(p,b,wi);
    if(pdf<=0. || wi.y<=0.)return vec3(0);
    return reflected(b,wi)*airSky(wi)*(camera.skyScale/pdf);
}
vec3 twoLevelCorrection(CameraRay ray,Diffuse b,Indirect fresh,uint seed){
#ifdef PRISM_TWO_LEVEL
    vec3 p=surfaceOrigin(ray.surface);
    vec3 mean=vec3(0);
    for(uint i=0u;i<8u;i++){
        vec3 wi=continuationSample(p,b,sobol(i,seed).xy);
        mean+=coarseIncident(p,b,wi);
    }
    return mean*.125-coarseIncident(p,b,fresh.direction);
#else
    return vec3(0);
#endif
}

vec3 indirectLight(CameraRay ray,Diffuse b,ivec2 sources,uint seed,DirectReservoir direct){
    uint rng=hash(seed^0x71422536u);
    uvec2 seeds=legSeeds(seed);
    vec3 p=surfaceOrigin(ray.surface);
#ifdef PRISM_WAVE
    Indirect fresh=queuedLeg(ray,b,seeds);
#else
    Indirect fresh=replayLeg(ray,b,seeds);
#endif
    IndirectReservoir pt=initialLeg(fresh);
#ifdef PRISM_PT
    for(int i=0;i<2;i++){
        if(sources[i]<0)continue;
        uvec4 record=historyRecords[sources[i]+PT_SLOT];
        mergeReplayLeg(pt,ray,b,record,false,fresh,rng);
        if(i==0)mutatePath(pt,ray,b,rng);
    }
#ifdef PRISM_PERSIST
    uint at=previousCell(p,b.n);
    if(at!=0u)mergeReplayLeg(pt,ray,b,loadSpatial(at+12u),false,fresh,rng);
#endif
#endif
    vec3 result=finishLeg(pt);
    float estimators=1.;
#ifdef PRISM_CONDITIONAL
    // Integrate suffixes conditionally on the *current* first scattering draw.
    IndirectReservoir suffix=initialLeg(fresh);
    for(int i=0;i<2;i++)if(sources[i]>=0)
        mergeReplayLeg(suffix,ray,b,historyRecords[sources[i]+SUFFIX_SLOT],true,fresh,rng);
    if(tileLeader(ray.pixel))historyRecords[destination(ray.pixel)+SUFFIX_SLOT]=packedPath(suffix);
    result+=finishLeg(suffix);
    estimators+=1.;
#endif
#ifdef PRISM_GI
    result+=resampleGI(ray,b,fresh,sources,rng);
    estimators+=1.;
#endif
    if(tileLeader(ray.pixel)){
        int dst=destination(ray.pixel)+PT_SLOT;
        historyRecords[dst]=packedPath(pt);
        historyRecords[dst+1]=floatBitsToUint(vec4(p,cameraCone().spread*distance(p,ray.origin)));
        atomicAdd(spatial[duplicateAddress(lineage(pt.selected.seeds),writeBank())],1u);
        publishWorld(p,b.n,direct,packedPath(pt),pt.selected.direction,pathTarget(abs(finishLeg(pt))));
    }
    return result/estimators+twoLevelCorrection(ray,b,fresh,hash(seed^0x76d14623u));
}
