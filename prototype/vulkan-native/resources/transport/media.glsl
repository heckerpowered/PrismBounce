// Only tagged MTL1 interfaces enclose a volume. A painted cutout on the
// boundary still owns its covered texels. Far terrain has no material ID.
bool opticalBoundary(Hit h){
#ifdef PRISM_MEDIA
    if(h.id==0xffffffffu || glassOptics(h.id)==0u)return false;
    return PRISM_MATERIAL_WORD(4u+8u*h.id+3u)!=1u ||
           !prismAcceptOpaqueOrCutout(h.id,h.uv,h.triangle,h.bary);
#else
    return false;
#endif
}

#ifdef PRISM_MEDIA
// Entries are one-based canonical MTL1 IDs. The highest priority is first.
// Equal priorities prefer the latest entry. Removing a buried region must
// leave the active medium unchanged even for non-LIFO overlaps.
const uint mediumOverflow=0xffffffffu;
uint mediumRecord(uint id){return material[transportTable()+9u]+1u+6u*id;}
uint regionId(uint id){return material[mediumRecord(id)];}
uint planeRegion(uint plane){
    uint tri=material[glassTable()+plane];
    return regionId(PRISM_MESH_WORD(meshTriangle(tri)+15u));
}
int mediumPriority(uint region){return int(material[mediumRecord(region-1u)+1u]);}
float mediumScattering(uint region){return uintBitsToFloat(material[mediumRecord(region-1u)+2u]);}
float mediumAnisotropy(uint region){return uintBitsToFloat(material[mediumRecord(region-1u)+3u]);}
float mediumDispersion(uint region){return region==0u?0.:uintBitsToFloat(material[mediumRecord(region-1u)+4u]);}
uint mediumGrid(uint region){return material[mediumRecord(region-1u)+5u];}
float mediumIor(uint region,float hero){
    if(region==0u)return 1.;
    float n=opticalIor(glassOptics(region-1u));
#ifdef PRISM_SPECTRAL
    if(hero>=0.){
        float micrometers=.38+.4*hero;
        n+=mediumDispersion(region)*(1./(micrometers*micrometers)-1./(.58756*.58756));
    }
#endif
    return n;
}

void leaveRegion(inout uvec4 layers,uint region){
    for(int i=0;i<4;i++){
        if(layers[i]!=region)continue;
        for(int k=i;k<3;k++)layers[k]=layers[k+1];
        layers.w=0u;
        return;
    }
}
void enterRegion(inout uvec4 layers,uint region){
    if(layers.w!=0u){
        layers.x=mediumOverflow;
        return;
    }
    int priority=mediumPriority(region);
    for(int i=0;i<4;i++){
        if(layers[i]==0u || mediumPriority(layers[i])<=priority){
            for(int k=3;k>i;k--)layers[k]=layers[k-1];
            layers[i]=region;
            return;
        }
    }
}

// Two touching blocks can contribute opposite faces at exactly the same
// distance. Resolve both before applying Snell's law, regardless of which
// triangle the acceleration structure picked. PBC1 limits this to known
// overlapping interiors. Old software captures use an oriented short ray.
uint opposingRegion(vec3 origin,vec3 direction,float t,uint triangle,vec3 normal){
    float slack=max(4.e-6,t*2.e-6);
    float lo=max(0.,t-slack),hi=t+slack;
    int side=dot(normal,direction)<0.?leavingBoundary:enteringBoundary;
    PrismMeshHit other;
#ifdef PRISM_CONTACTS
    uint table=prismContactTable(),peers=table+5u+material[table+1u];
    uint begin=material[table+4u+triangle],end=material[table+5u+triangle];
    for(uint i=begin;i<end;i++){
        if(prismMeshTriangle(material[peers+i],origin,direction,lo,hi,side,other) &&
           dot(other.geometricNormal,normal)<-.99999)return regionId(other.materialId);
    }
#else
    if(prismMeshTraceRaw(origin,direction,lo,hi,side,other) &&
       dot(other.geometricNormal,normal)<-.99999)return regionId(other.materialId);
#endif
    return 0u;
}

uvec4 crossedLayers(uvec4 layers,vec3 origin,vec3 direction,float t,uint triangle,uint id,vec3 normal){
    uint region=regionId(id);
    uint other=opposingRegion(origin,direction,t,triangle,normal);
    if(region==other)return layers;
    bool entering=dot(direction,normal)<0.;
    uint before=entering?other:region,after=entering?region:other;
    if(before!=0u)leaveRegion(layers,before);
    if(after!=0u)enterRegion(layers,after);
    return layers;
}

// Begin above the captured mesh, outside all closed media. A small fixed
// tilt avoids looking along block seams when the camera is grid-aligned.
uvec4 mediaAt(vec3 point){
    vec3 direction=normalize(vec3(.00137,-1.,-.00231));
    float lengthToPoint=(prismReadMeshVec3(7u).y+1.-point.y)/(-direction.y);
    vec3 origin=point-direction*lengthToPoint;
    uvec4 layers=uvec4(0);
    float start=0.;
    for(uint i=0u;i<PRISM_MESH_WORD(2u) && start<lengthToPoint;i++){
        PrismMeshHit h;
        if(!prismMeshTraceRaw(origin,direction,start,lengthToPoint,glassBoundaries,h))break;
        layers=crossedLayers(layers,origin,direction,h.t,h.triangle,h.materialId,h.geometricNormal);
        if(layers.x==mediumOverflow)break;
        start=h.t+max(4.e-6,h.t*2.e-6);
    }
    return layers;
}

uvec4 cameraLayers(vec3 origin){
    if(material[glassTable()]==0u)return uvec4(0);
    uvec4 layers=historyRecords[historyRecords.length()-1];
    // Finite apertures and diffusion probes may begin across an interface.
    vec3 delta=origin-camera.eyeFov.xyz;
    float extent=length(delta);
    if(extent>1.e-6 && traceOccluded(camera.eyeFov.xyz,delta/extent,0.,extent,glassBoundaries))
        return mediaAt(origin);
    return layers;
}

// RR takes the normal-incidence specular albedo. Use the media on the
// two sides of this boundary, including when the camera is submerged.
float opticalGuide(vec3 origin,vec3 direction,Hit h){
    uvec4 before=cameraLayers(origin);
    if(before.x==mediumOverflow)return 0.;
    uvec4 after=crossedLayers(before,origin,direction,distance(origin,h.point),
                              h.triangle,h.id,h.geometricNormal);
    if(after.x==mediumOverflow)return 0.;
    float n1=mediumIor(before.x,-1.),n2=mediumIor(after.x,-1.);
    float r=(n1-n2)/(n1+n2);
    return r*r;
}

#endif

// Spectral connections must use the camera packet for their geometry as
// well as their absorption. RGB fog, pilots and photon launches have no
// wavelength packet. A negative hero selects the captured RGB optics.
// pdfScale converts a density at the light to incident solid angle,
// divided by the continuation's discrete Fresnel branch probabilities.
struct OpticalFilter {vec4 gain;float hero;bool dispersive;float pdfScale;};
OpticalFilter rgbFilter(){return OpticalFilter(vec4(1),-1.,false,1.);}
OpticalFilter pathFilter(PathWeight w){
#if defined(PRISM_SPECTRAL) && defined(PRISM_MEDIA) && !defined(PASS_VISIBILITY)
    return OpticalFilter(vec4(1),w.hero,false,1.);
#else
    return rgbFilter();
#endif
}
vec3 filterIncident(inout PathWeight w,OpticalFilter beam,vec3 incident){
#ifdef PRISM_SPECTRAL
    if(beam.hero>=0.){
        if(beam.dispersive)isolateHero(w);
        w.beta*=beam.gain;
        return incident;
    }
#endif
    // The visibility pilot evaluates its own RGB response and skips beta.
    return incident*beam.gain.rgb;
}
float planeIor(uint id,uint optics,inout OpticalFilter beam){
#if defined(PRISM_SPECTRAL) && defined(PRISM_MEDIA)
    if(beam.hero>=0.){
        uint region=planeRegion(id);
        beam.dispersive=beam.dispersive || mediumDispersion(region)>0.;
        return mediumIor(region,beam.hero);
    }
#endif
    return opticalIor(optics);
}
vec4 opticalAbsorption(uint optics,float hero,float span){
    if(span<=0.)return vec4(1);
    vec3 unitT=unpackUnorm4x8(optics).rgb;
#ifdef PRISM_SPECTRAL
    if(hero>=0.)return pow(clamp(upsample(unitT,hero),0.,1.),vec4(span));
#endif
    return vec4(pow(unitT,vec3(span)),1.);
}

#ifdef PRISM_MEDIA
// On a sampled free flight the no-collision probability already accounts
// for out-scattering. Deterministic visibility segments include it explicitly.
void absorbSegment(inout PathWeight w,uint region,float span){
    w.beta*=opticalAbsorption(glassOptics(region-1u),w.hero,span);
}
#endif
