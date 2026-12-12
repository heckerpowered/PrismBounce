// Sample the truncated diffusion profile along the normal or either
// tangent. Side projections retain support on curved and thin surfaces.
uint subsurfaceGroup(uint triangle){
    return material[material[transportTable()+8u]+triangle];
}

float diffusionWeight(vec3 delta,vec3 normal,mat3 frame,float radius){
    float chord=length(delta);
    if(chord>8.*radius)return 0.;
    // Balance all three projected area densities. The common radial
    // normalization cancels. Intersection selection is accounted for separately.
    float densityRatio=0.;
    for(int i=0;i<3;i++){
        vec3 axis=frame[i];
        float radial=length(delta-axis*dot(delta,axis));
        float ratio=exp((chord-radial)/radius)*max(chord,1.e-7)/max(radial,1.e-7);
        densityRatio+=(i==2?.5:.25)*abs(dot(axis,normal))*ratio;
    }
    return densityRatio>0.?1./densityRatio:0.;
}

vec3 diffuseExit(CameraRay ray,float radius,uint group,uint seed){
    Hit entry=ray.surface;
    mat2x3 basis=tangentFrame(entry.normal);
    mat3 frame=mat3(basis[0],basis[1],entry.normal);
    float pick=sample01(seed);
    int k=pick<.5?2:pick<.75?0:1;
    float phi=twoPi*sample01(seed);
    float radial=-radius*log(1.-(1.-exp(-8.))*sample01(seed));
    vec3 offset=radial*(cos(phi)*frame[(k+1)%3]+sin(phi)*frame[(k+2)%3]);
    vec3 axis=frame[k]*(sample01(seed)<.5?-1.:1.);
    float halfLength=sqrt(max(0.,64.*radius*radius-radial*radial));
    vec3 start=entry.point+offset+axis*halfLength;
    float t=0.;
    uint count=0u;
    PrismMeshHit selected;
    for(int i=0;i<16;i++){
        PrismMeshHit candidate;
        if(!prismMeshTrace(start,-axis,t,2.*halfLength,candidate))break;
        t=candidate.t+max(1.e-6,candidate.t*1.e-6);
        if(candidate.materialId!=entry.id || subsurfaceGroup(candidate.triangle)!=group)continue;
        count++;
        if(sample01(seed)*float(count)<1.)selected=candidate;
    }
    if(count==0u)return vec3(0);
    vec3 wo=selected.geometricNormal;
    Hit exitHit=decodeTriangle(selected.triangle,selected.bary,-wo);
    float weight=diffusionWeight(exitHit.point-entry.point,wo,frame,radius);
    if(weight<=0.)return vec3(0);
    CameraRay exitRay=CameraRay(ray.pixel,-wo,true,exitHit,0.,exitHit.point);
    vec3 lighting=tracePath(exitRay,false,seed,seed,0x51b7d22bu);
    // Self-emission is already evaluated once at the visible entry point.
    lighting-=contribution(initialWeight(seed),prismEmittedRadiance(exitHit.id,exitHit.uv));
    return lighting*(float(count)*weight);
}

float scatterFraction(uint id){return uintBitsToFloat(material[surfaceTable(id)+4u]);}

#ifdef PASS_VCM_CAMERA
// The photo samples the same material mixture independently at every
// iteration. There is no temporal or interactive reservoir in this pass.
vec3 photograph(CameraRay ray,uint stream,uint index,uint pixelSeed){
    float radius=ray.hit?scatterRadius(ray.surface.id):0.;
    if(radius<=0. || sobol(index,pixelSeed^0x2375b3adu).x>=scatterFraction(ray.surface.id))
        return tracePath(ray,false,stream,index,pixelSeed);
    Hit h=ray.surface;
    float d=distance(ray.origin,h.point);
    uint fogRng=hash(hash(stream)^0x6e624eb7u);
    FogSegment fog=fogBetween(FogViewSegment(ray.origin,ray.direction,d),ray.frontierTau,ray.pixel,false,fogRng);
    vec3 transmittance;
    vec3 air=aerialPerspective(ray.origin,ray.direction,d,transmittance);
    vec3 scattered=diffuseExit(ray,radius,subsurfaceGroup(h.triangle),hash(stream^0xa2fd1967u));
    if(dot(h.geometricNormal,-ray.direction)>0.)
        scattered+=contribution(initialWeight(stream),prismEmittedRadiance(h.id,h.uv));
    return fog.addedRadiance+fog.transmittance*(air+transmittance*scattered);
}
#endif
