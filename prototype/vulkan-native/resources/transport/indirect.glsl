// The two seeds describe either a direct emitter proposal or a BSDF prefix
// (two 16-bit variates) and its suffix. The path record is 16 bytes in both
// cases. GI reconnection geometry uses separate records.
struct PathCandidate {
    uvec2 seeds;
    vec3 value,direction,endpoint,normal;
    float pdf;
    uint triangle;
    vec2 bary;
    vec3 incident;
    bool direct;
};
struct TransportReservoir {
    PathCandidate selected;
    float total,target,mass;
    uint age,ancestor;
};
float indirectTarget(vec3 c){return max(1.e-6,resamplingTarget(c));}
const uint DIRECT_PATH=0x80000000u;
const uint ORIGIN_MASK=0x00ffffffu;
const uint NO_ORIGIN=0xffffffffu;
uvec4 packedPath(TransportReservoir r,uint tile){
    uint mass=uint(clamp(round(2.*r.mass),1.,15.));
    uint origin=r.ancestor==NO_ORIGIN?tile:r.ancestor;
    uint meta=(r.selected.direct?DIRECT_PATH:0u)|(r.age<<28u)|(mass<<24u)|origin;
    return uvec4(r.selected.seeds,floatBitsToUint(r.total/(r.mass*r.target)),meta);
}

uvec2 legSeeds(uint seed){
    return uvec2(hash(seed^0xe51cba97u),hash(seed^0x843fabd1u));
}
uint indirectSeed(uint stream){return hash(stream^0x194abd21u);}

PathState initialPath(CameraRay ray,SurfaceBsdf b,uvec2 seeds,vec3 wi,float pdf){
    vec3 p=surfaceOrigin(ray.surface);
    RayCone cone=cameraCone();
    advanceCone(cone,length(p-ray.origin));
    scatterCone(cone,b,wi);
    PathWeight weight=initialWeight(seeds.y);
    scatterWeight(weight,b,wi);
    weight.beta/=pdf;
    return PathState(p,wi,b.n,pdf,cone,weight,vec3(0),vec3(0),vec3(0),uvec4(0),1.);
}
#ifdef PRISM_WAVE
PathCandidate queuedLeg(CameraRay ray,SurfaceBsdf b,uvec2 seeds);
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

PathCandidate evaluateLeg(CameraRay ray,SurfaceBsdf b,uvec2 seeds,vec3 wi,float pdf,bool hit,Hit next,vec3 incident){
    vec3 p=surfaceOrigin(ray.surface);
    PathCandidate leg=PathCandidate(seeds,vec3(0),wi,vec3(0),vec3(0),pdf,0u,vec2(0),vec3(-1),false);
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
    if(hit && incident.x>=0. && !opticalBoundary(next)){
        integrateSegment(state,continuation,distance(p,next.point),false,1,hash(seeds.y+0x9e3779b9u));
        leg.value=state.radiance+state.throughput.beta.rgb*incident;
        leg.incident=incident;
        return leg;
    }
#endif
    state=traceFrom(continuation,false,seeds.y,seeds.y,0x86fa14b3u,1,b.n,pdf,state.cone,state.throughput);
    leg.value=state.radiance;
    if(hit && !opticalBoundary(next))
        leg.incident=reflectedIncident(leg.value,state.segmentRadiance,state.segmentWeight);
    return leg;
}

PathCandidate sampleLeg(CameraRay ray,SurfaceBsdf b,uvec2 seeds,vec3 wi){
    vec3 p=surfaceOrigin(ray.surface);
    float pdf=continuationPdf(p,b,wi);
    Hit next;
    bool hit=pdf>1.e-9 && dot(wi,b.n)>0. && trace(p,wi,sceneRayLimit(p),next);
    return evaluateLeg(ray,b,seeds,wi,pdf,hit,next,vec3(-1));
}

// The leader prepass traced the exact same pinhole prefix. Far terrain
// needs its procedural height, so leave that uncommon case to normal tracing.
bool firstIntersection(ivec2 pixel,vec3 origin,vec3 direction,out Hit hit){
#ifdef PRISM_SPATIAL
    if(canUseLeader(pixel)){
        uvec4 endpoint=historyRecords[selfRecord(pixel)+CURRENT_END];
        if(endpoint.w==0u)return false;
        if(endpoint.w!=0xffffffffu){
            hit=decodeTriangle(endpoint.w-1u,uintBitsToFloat(endpoint.xy),direction);
            return true;
        }
    }
#endif
    return trace(origin,direction,sceneRayLimit(origin),hit);
}

#ifndef PRISM_WAVE
PathCandidate initialLegSample(CameraRay ray,SurfaceBsdf b,uvec2 seeds){
    vec3 p=surfaceOrigin(ray.surface);
    vec3 wi=continuationSample(p,b,unitSquare16(seeds.x));
    float pdf=continuationPdf(p,b,wi);
    Hit hit;
    bool found=pdf>1.e-9 && dot(wi,b.n)>0. && firstIntersection(ray.pixel,p,wi,hit);
    return evaluateLeg(ray,b,seeds,wi,pdf,found,hit,vec3(-1));
}
#endif

// Conditional candidates have the same prefix and therefore the same first
// intersection. Only the new suffix and its wavelength packet are replayed.
PathCandidate replaySuffix(CameraRay ray,SurfaceBsdf b,PathCandidate prefix,uint suffix){
    uvec2 seeds=uvec2(prefix.seeds.x,suffix);
    if(prefix.triangle==0xffffffffu)return sampleLeg(ray,b,seeds,prefix.direction);
    Hit h;
    if(prefix.triangle!=0u)h=decodeTriangle(prefix.triangle-1u,prefix.bary,prefix.direction);
    return evaluateLeg(ray,b,seeds,prefix.direction,prefix.pdf,prefix.triangle!=0u,h,vec3(-1));
}
PathCandidate replayLeg(CameraRay ray,SurfaceBsdf b,uvec2 seeds){
    return sampleLeg(ray,b,seeds,continuationSample(surfaceOrigin(ray.surface),b,unitSquare16(seeds.x)));
}
TransportReservoir initialLeg(PathCandidate leg){
    float target=indirectTarget(leg.value);
    return TransportReservoir(leg,target,target,1.,0u,NO_ORIGIN);
}
bool mergeLeg(inout TransportReservoir r,PathCandidate candidate,float correction,float mass,uint age,inout uint rng){
    float target=indirectTarget(candidate.value);
    float weight=target*correction*mass;
    if(weight<0. || isnan(weight) || isinf(weight))return false;
    r.total+=weight;
    r.mass+=mass;
    if(sample01(rng)*r.total<weight){
        r.target=target;
        r.selected=candidate;
        r.age=age;
        return true;
    }
    return false;
}
vec3 finishLeg(TransportReservoir r){return r.selected.value*(r.total/(r.mass*r.target));}

PathCandidate emitterLeg(uvec2 seeds,vec3 estimate){
    return PathCandidate(seeds,estimate,vec3(0),vec3(0),vec3(0),0.,0u,vec2(0),vec3(-1),true);
}
PathCandidate replayTransport(CameraRay ray,SurfaceBsdf b,uvec2 seeds,bool direct){
#ifdef PRISM_JOINT_PT
    if(direct){
        DirectReservoir r;
        return emitterLeg(seeds,directStratum(surfaceOrigin(ray.surface),b,seeds,r));
    }
#endif
    return replayLeg(ray,b,seeds);
}

void mergeReplayLeg(inout TransportReservoir r,CameraRay ray,SurfaceBsdf b,uvec4 record,
                    bool suffixOnly,PathCandidate prefix,uint newOrigin,inout uint rng){
    uint age=(record.w>>28u)&7u,ancestor=record.w&ORIGIN_MASK;
    if(record.z==0u || age>=7u)return;
    bool direct=(record.w&DIRECT_PATH)!=0u;
    bool previous=newOrigin==NO_ORIGIN;
    uint origin=previous?ancestor:newOrigin;
    if(!suffixOnly && origin>=ORIGINS)return;
    // A spatial sample can win at both ends of a pair while it still has
    // age zero. Keep its original tile until it leaves the duplication map.
    uint copies=1u;
    if(!suffixOnly && previous)copies=copiesOfPath(ancestor,direct,age);
    float mass=min(4.,.5*float((record.w>>24u)&15u))/float(copies);
    PathCandidate candidate=suffixOnly?replaySuffix(ray,b,prefix,record.y)
        :replayTransport(ray,b,record.xy,direct);
    if(mergeLeg(r,candidate,uintBitsToFloat(record.z),mass,previous?age+1u:0u,rng))
        r.ancestor=origin;
}

vec3 mutatePath(inout TransportReservoir r,CameraRay ray,SurfaceBsdf b,bool joint,inout uint rng){
    vec3 current=finishLeg(r);
#ifdef PRISM_MCMC
    // Every move has an equally likely reverse, including switching the
    // direct/indirect tag. Keep the reservoir total fixed on acceptance.
    uvec2 proposal=r.selected.seeds;
    bool direct=r.selected.direct;
    float move=sample01(rng);
    if(joint && move<.125){
        direct=!direct;
    }else if(move<.75){
        uint delta=hash(rng^0xfca112u);
        ivec2 stepSize=ivec2(int(delta&4095u),int((delta>>12u)&4095u))-2048;
        if(sample01(rng)<.5)stepSize=-stepSize;
        uvec2 uv=(uvec2(proposal.x,proposal.x>>16u)+uvec2(stepSize))&65535u;
        proposal.x=uv.x|(uv.y<<16u);
    }else{
        // XOR is its own inverse for every mask, even conditional on taking
        // this branch. Replacing the suffix would require a uniform proposal.
        proposal.y^=hash(rng^0xc08712adu);
    }
    if(direct==r.selected.direct && all(equal(proposal,r.selected.seeds)))return current;
    PathCandidate next=replayTransport(ray,b,proposal,direct);
    if(any(isnan(next.value)) || any(isinf(next.value)))return current;
    float target=indirectTarget(next.value);
    float acceptance=min(1.,target/r.target);
    // The current pixel can integrate out the last accept/reject draw.
    // Only the actual chain state goes into the reservoir and the guide.
    vec3 proposed=next.value*(r.total/(r.mass*target));
    if(sample01(rng)<acceptance){
        r.selected=next;
        r.target=target;
        r.age=0u;
        // A mutation and the original sample can survive on different tiles.
        r.ancestor=ORIGINS-screenTiles()+birthTile(ray.pixel);
    }
    return mix(current,proposed,acceptance);
#else
    return current;
#endif
}

// A shared edge must be above both normals even at the old receiver,
// whose UV and shading frame are no longer available. For a unit ray,
// dot(wi, center) - radius bounds both cosines from below. Keep the
// existing one-word record. The .02 grazing margin covers SNORM8 rounding.
uint receiverSupport(SurfaceBsdf b){
    vec3 center=.5*(b.n+b.shadingNormal);
    return packSnorm4x8(vec4(center,.5*length(b.n-b.shadingNormal)));
}

#ifdef PRISM_GI
// Project one solid-angle sample onto the other receiver. Reject grazing,
// overly concentrated or subpixel footprints symmetrically in both directions.
const int knownVisible=-1;
bool reconnectible(vec3 origin,uint receiver,vec3 endpoint,vec3 endpointNormal,float footprint,int query){
    vec3 d=endpoint-origin;
    float d2=dot(d,d);
    if(d2<1.e-8)return false;
    vec3 wi=d*inversesqrt(d2);
    vec4 support=unpackSnorm4x8(receiver);
    if(dot(wi,support.xyz)<.02+support.w || -dot(wi,endpointNormal)<.02)return false;
    if(d2<footprint*footprint)return false;
    if(query==knownVisible)return true;
    vec3 delta=offsetPlane(endpoint,endpointNormal,1.)-origin;
    float d1=length(delta);
    return d1>1.e-6 && !traceOccluded(origin,delta/d1,0.,d1,query);
}
float areaJacobian(vec3 start,vec3 endpoint,vec3 n){
    vec3 d=endpoint-start;
    float d2=max(1.e-12,dot(d,d));
    return abs(dot(n,d))/(d2*sqrt(d2));
}

// Pairwise MIS needs to know whether the *source* view could have
// produced this edge, including the endpoint's opacity at that time.
bool coveredAtSource(PathCandidate fresh,int query){
#ifdef PRISM_MEDIA
    // A delta chain depends on the incident direction. Its PT seeds may be
    // replayed, but it has no shiftable diffuse endpoint for GI.
    uint idAtHit=PRISM_MESH_WORD(meshTriangle(fresh.triangle-1u)+15u);
    if(glassOptics(idAtHit)!=0u)return false;
#endif
#ifdef PRISM_HASH_ALPHA
    if(query==previousCameraRay){
        uint triangle=fresh.triangle-1u,at=meshTriangle(triangle);
        uint id=PRISM_MESH_WORD(at+15u);
        if(PRISM_MATERIAL_WORD(4u+8u*id+3u)==1u){
            vec2 uv=prismReadMeshVec2(at+9u);
            uv+=uvEdges(at,uv)*fresh.bary;
            return prismAcceptSurface(id,uv,query,triangle,fresh.bary);
        }
    }
#endif
    return true;
}

vec3 resampleGI(CameraRay ray,SurfaceBsdf b,PathCandidate fresh,ivec2 sources,inout uint rng){
    vec3 origin=surfaceOrigin(ray.surface);
    uint receiver=receiverSupport(b);
    float footprint=cameraCone().spread*distance(origin,ray.origin);
    TransportReservoir result=initialLeg(fresh);
    float canonical=1.,groups=1.;
    for(int i=0;i<2;i++){
        if(sources[i]<0)continue;
        vec4 oldOrigin;
        uvec4 endpoint,secondary,meta;
        bool paired=false,sharedPath=false,canShift=false;
        int sourceQuery=previousCameraRay;
#ifdef PRISM_SPATIAL
        if(sources[i]>=historyBase(2)){
            ivec2 tile=spatialTile(sources[i]);
            CameraRay other=visibleRay(tile*tileWidth());
            vec3 q=surfaceOrigin(other.surface);
            oldOrigin=vec4(q,cameraCone().spread*distance(q,other.origin));
            endpoint=historyRecords[sources[i]+CURRENT_END];
            secondary=historyRecords[sources[i]+CURRENT_PREFIX];
            meta=uvec4(floatBitsToUint(1.),0u,0u,0u);
            sourceQuery=cameraRay;
            // Only the reciprocal neighbor has a precomputed cross edge.
            paired=canUseLeader(ray.pixel) && all(equal(tile,pairedTile(ray.pixel/tileWidth())));
            if(paired){
                sharedPath=historyRecords[selfRecord(ray.pixel)+CURRENT_META].w!=0u;
                canShift=historyRecords[sources[i]+CURRENT_META].w!=0u;
            }
        }else
#endif
        {
            int src=sources[i]+GI_SLOT;
            oldOrigin=uintBitsToFloat(historyRecords[src+3]);
            endpoint=historyRecords[src];
            secondary=historyRecords[src+1];
            meta=historyRecords[src+2];
        }
        uint previousReceiver=secondary.x;
        if(meta.x==0u || meta.y>=6u)continue;
        float minDiameter=max(footprint,oldOrigin.w);
        // Pairwise balance. Both leaders have already tested the same two
        // cross edges. All other receivers must test their own connections.
        if(!paired)sharedPath=fresh.triangle-1u<PRISM_MESH_WORD(2u) &&
            reconnectible(origin,receiver,fresh.endpoint,fresh.normal,minDiameter,knownVisible) &&
            coveredAtSource(fresh,sourceQuery) &&
            reconnectible(oldOrigin.xyz,previousReceiver,fresh.endpoint,fresh.normal,minDiameter,sourceQuery);
        groups+=1.;
        canonical+=sharedPath?.5:1.;
        if(endpoint.w-1u>=PRISM_MESH_WORD(2u))continue;
        vec2 bary=uintBitsToFloat(endpoint.xy);
        vec3 point=trianglePoint(endpoint.w-1u,bary),normal=decodeNormal(endpoint.z);
        if(!paired)canShift=reconnectible(origin,receiver,point,normal,minDiameter,cameraRay) &&
            reconnectible(oldOrigin.xyz,previousReceiver,point,normal,minDiameter,knownVisible);
        if(!canShift)continue;
        vec3 wi=normalize(point-origin);
        Hit hit=decodeTriangle(endpoint.w-1u,bary,wi);
        if(opticalBoundary(hit))continue;
        if(!prismAcceptOpaqueOrCutout(hit.id,hit.uv,hit.triangle,bary))continue;
        vec3 incident=vec3(-1);
#ifndef PRISM_SPECTRAL
        // Lambertian radiance is view independent. For EON, keep only close
        // directions and refresh frequently. Re-evaluate all emissive MIS.
        vec4 cached=vec4(unpackHalf2x16(meta.z),unpackHalf2x16(meta.w));
        float alignment=dot(wi,normalize(point-oldOrigin.xyz));
        bool compatible=!hasPbr(hit.id) && (materialRoughness(hit.id)==0. || (alignment>.995 && meta.y<2u));
        if(cached.w>0. && compatible && PRISM_EMITTER_WORD(11u+4u*hit.id)==0u)incident=cached.rgb;
#endif
        PathCandidate shifted=evaluateLeg(ray,b,secondary.zw,wi,continuationPdf(origin,b,wi),true,hit,incident);
        float sourcePdf=uintBitsToFloat(secondary.y);
        float jacobian=areaJacobian(origin,point,normal)/max(1.e-20,areaJacobian(oldOrigin.xyz,point,normal));
        float correction=uintBitsToFloat(meta.x)*jacobian*shifted.pdf/max(1.e-15,sourcePdf);
        mergeLeg(result,shifted,correction,.5,1u+meta.y,rng);
    }
    if(canonical>1.)mergeLeg(result,fresh,1.,canonical-1.,0u,rng);
    result.mass=groups;
    if(tileLeader(ray.pixel)){
        int at=destination(ray.pixel)+GI_SLOT;
        historyRecords[at+3]=floatBitsToUint(vec4(origin,footprint));
        PathCandidate chosen=result.selected;
        historyRecords[at]=uvec4(floatBitsToUint(chosen.bary),encodeNormal(chosen.normal),chosen.triangle);
        historyRecords[at+1]=uvec4(receiver,floatBitsToUint(chosen.pdf),chosen.seeds);
        historyRecords[at+2]=uvec4(floatBitsToUint(result.total/(result.mass*result.target)),result.age,
            packHalf2x16(chosen.incident.xy),packHalf2x16(vec2(chosen.incident.z,float(chosen.incident.x>=0.))));
    }
    return finishLeg(result);
}

#endif

vec3 resampledLighting(CameraRay ray,SurfaceBsdf b,ivec2 sources,uint stream){
    uint seed=indirectSeed(stream),rng=hash(seed^0x71422536u);
    uvec2 seeds=legSeeds(seed),lightSeeds=uvec2(hash(stream^0x9f4dff5u),stream);
    vec3 p=surfaceOrigin(ray.surface);
    DirectReservoir direct;
    vec3 firstLight;
    ivec2 surfaceSources=sources;
#ifdef PRISM_SPATIAL
    int partner=spatialPartner(ray);
    if(partner>=0)surfaceSources.y=partner;
#ifdef PRISM_DISOCCLUSION
    if(haveHistory() && surfaceSources.x<0)surfaceSources.x=disocclusionSource(ray);
#endif
#endif
    vec3 di=resampleDirect(ray,b,surfaceSources,lightSeeds,direct,firstLight);
#ifdef PRISM_WAVE
    PathCandidate fresh=queuedLeg(ray,b,seeds);
#else
    PathCandidate fresh=initialLegSample(ray,b,seeds);
#endif
    TransportReservoir pt=initialLeg(fresh);
    bool joint=false;
#ifdef PRISM_JOINT_PT
    joint=PRISM_EMITTER_WORD(3u)>0u;
    if(joint){
        // One draw from each equally probable stratum. Their contributions
        // add to a complete direct + continuation estimate of mass one.
        pt.mass=.5;
        mergeLeg(pt,emitterLeg(lightSeeds,firstLight),2.,.5,0u,rng);
    }
#endif
#ifdef PRISM_PT
    for(int i=0;i<2;i++){
        if(surfaceSources[i]<0)continue;
#ifdef PRISM_SPATIAL
        if(surfaceSources[i]>=historyBase(2)){
            uvec4 record=historyRecords[surfaceSources[i]+CURRENT_PT];
            mergeReplayLeg(pt,ray,b,record,false,fresh,record.w&ORIGIN_MASK,rng);
            continue;
        }
#endif
        uvec4 record=historyRecords[surfaceSources[i]+PT_SLOT];
        mergeReplayLeg(pt,ray,b,record,false,fresh,NO_ORIGIN,rng);
    }
#ifdef PRISM_PERSIST
    uint at=previousCell(p,b.n);
    if(at!=0u){
        // A cell that was merely carried last frame is absent from that
        // frame's duplication map. All receivers reactivating it share an ID.
        uint cell=((at-WORLD_START)/WORLD_WORDS)%WORLD_CELLS;
        uint origin=spatial[at]==0u?screenTiles()+cell:NO_ORIGIN;
        mergeReplayLeg(pt,ray,b,loadSpatial(at+12u),false,fresh,origin,rng);
    }
#endif
    vec3 transport=mutatePath(pt,ray,b,joint,rng);
#else
    vec3 transport=finishLeg(pt);
#endif
    vec3 result=joint?transport:di+transport;
    float estimators=1.;
    uint tile=birthTile(ray.pixel);
#ifdef PRISM_CONDITIONAL
    // Integrate suffixes conditionally on the *current* first scattering draw.
    TransportReservoir suffix=initialLeg(fresh);
    for(int i=0;i<2;i++)if(sources[i]>=0)
        mergeReplayLeg(suffix,ray,b,historyRecords[sources[i]+SUFFIX_SLOT],true,fresh,NO_ORIGIN,rng);
    if(tileLeader(ray.pixel))historyRecords[destination(ray.pixel)+SUFFIX_SLOT]=packedPath(suffix,tile);
    result+=di+finishLeg(suffix);
    estimators+=1.;
#endif
#ifdef PRISM_GI
    result+=di+resampleGI(ray,b,fresh,surfaceSources,rng);
    estimators+=1.;
#endif
#if !defined(PRISM_GI) && !defined(PRISM_CONDITIONAL)
    if(joint){
        result+=di+fresh.value;
        estimators+=1.;
    }
#endif
    uint newCell=0u;
    if(tileLeader(ray.pixel)){
        uvec4 packed=packedPath(pt,tile);
#ifdef PRISM_PT
        historyRecords[destination(ray.pixel)+PT_SLOT]=packed;
        countPath(packed.w&ORIGIN_MASK,pt.selected.direct,pt.age);
#endif
#if defined(PRISM_PERSIST) || defined(PRISM_PG) || defined(PRISM_TWO_LEVEL)
        // Direct-light proposals already drive NEE-AT. Feed only true BSDF
        // continuations into the directional guide.
        vec3 direction=pt.selected.direct?fresh.direction:pt.selected.direction;
        vec3 guided=pt.selected.direct?fresh.value:finishLeg(pt);
        newCell=publishWorld(p,b.n,direct,packed,direction,resamplingTarget(guided));
#endif
    }
    result/=estimators;
#ifdef PRISM_TWO_LEVEL
    result+=twoLevelCorrection(previousCell(p,b.n),newCell,b,fresh.direction,fresh.pdf,
                               fresh.value,result,hash(seed^0x76d14623u));
#endif
    return result;
}
