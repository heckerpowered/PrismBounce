// Realtime next-event partition. A single visibility query along the
// chord either completes a straight edge, rejects a blocker, or supplies
// the first interface for the specular solver. Off-chord solutions retain
// their full continuation contribution when this proposal cannot reach them.
uint supportBounds(uint count){return glassTable()+1u+count+PRISM_MESH_WORD(2u);}

float mirrorShare(){
#ifdef PRISM_EXTENDED_GLASS
    return material[glassTable()]>0u?.0625:0.;
#else
    return 0.;
#endif
}

float mirrorProbability(uint id){
    uint cdf=supportBounds(material[glassTable()])+6u;
    return mirrorShare()*(uintBitsToFloat(material[cdf+id])-uintBitsToFloat(material[cdf+id-1u]));
}

uint selectMirror(float u){
    uint lo=0u,hi=material[glassTable()];
    uint cdf=supportBounds(hi)+6u;
    while(hi-lo>1u){
        uint mid=(lo+hi)>>1u;
        if(u<uintBitsToFloat(material[cdf+mid]))hi=mid;
        else lo=mid;
    }
    return hi;
}

bool mayCrossGlass(vec3 p,vec3 d,float limit,uint count){
    if(count<2u)return false;
    uint at=supportBounds(count);
    vec3 lo=scenePoint(at),hi=scenePoint(at+3u);
    vec3 pad=vec3(connectionEpsilon)+max(abs(lo),abs(hi))*2.e-6;
    float entry;
    return prismMeshBounds(p,d,lo-pad,hi+pad,0.,limit,entry);
}

// A back-facing chord can still seed a front-facing refracted path.
// Reject it only after excluding any transmissive supports.
bool chordConnection(vec3 p,vec3 end,vec3 nl,bool sky,bool allowStraight,out uvec2 ids){
    ids=uvec2(0);
    vec3 delta=sky?end:offsetPlane(end,nl,1.)-p;
    float limit=sky?sceneRayLimit(p):length(delta);
    if(limit<=pathRayMin)return false;
    vec3 d=sky?delta:delta/limit;
    uint count=material[glassTable()];
    if(!mayCrossGlass(p,d,limit,count))return allowStraight && !traceOccluded(p,d,pathRayMin,limit,surfaceShadow);

    PrismMeshHit first;
    if(!prismMeshTraceRaw(p,d,pathRayMin,limit,surfaceShadow,first)){
        if(!allowStraight)return false;
        FarHit terrain;
        float height;
        return !terrainHit(p,d,pathRayMin,limit,terrain,height);
    }
    if(glassOptics(first.materialId)==0u || dot(first.geometricNormal,d)>=0.)return false;
    GlassPair pane;
    if(!finishGlassPair(p,d,limit,first,pane))return false;
    ids=pane.planes;
    float remaining=limit-distance(pane.exitPoint,p);
    GlassPair second;
    if(twoPanes(count) && remaining>connectionEpsilon && seedGlassPair(pane.exitPoint,d,remaining,second))
        ids=uvec2(packPane(pane.planes),packPane(second.planes));
    return true;
}

// For a sky endpoint 'end' is already an exterior direction. Mirror PMFs
// come from the uploaded CDF differences so float rounding is shared by
// generation and replay. No visibility test is needed to sample a mirror.
bool selectConnection(vec3 p,vec3 end,vec3 nl,bool sky,bool allowStraight,uint rng,out uvec2 ids,out float pmf){
    float mirror=mirrorShare();
    if(mirror>0. && sample01(rng)<mirror){
        ids=uvec2(selectMirror(sample01(rng)),0u);
        pmf=mirrorProbability(ids.x);
        return pmf>0.;
    }
    pmf=1.-mirror;
    return chordConnection(p,end,nl,sky,allowStraight,ids);
}

float replayConnection(vec3 p,vec3 end,vec3 nl,bool sky,uvec2 ids){
    if(ids.y==0u)return mirrorProbability(ids.x);
    uvec2 chosen;
    if(!chordConnection(p,end,nl,sky,false,chosen) || any(notEqual(chosen,ids)))return 0.;
    return 1.-mirrorShare();
}
