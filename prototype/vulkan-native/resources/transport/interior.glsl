// Direct lighting at a scattering point or a surface inside one closed
// medium. Start with the straight local edge. A second proposal connects
// through one smooth exit to air. Further interfaces remain in continuation.
struct ExitPlane {
    vec3 point,normal;
    uint id,optics;
    float ior;
};

bool readExit(vec3 p,uint region,float hero,uint id,out ExitPlane plane){
    if(id==0u || planeRegion(id)!=region)return false;
    plane.id=id;
    readGlassPlane(id,plane.point,plane.normal,plane.optics);
    plane.ior=mediumIor(region,hero);
    return dot(plane.point-p,plane.normal)>connectionEpsilon;
}

// Bias toward the face cut by the unrefracted chord. A small uniform
// component is essential at edges, where refraction can change that face.
uint preferredExit(vec3 p,uint region,vec3 direction,float extent){
    PrismMeshHit hit;
    uint preferred=0u;
    if(prismMeshTraceRaw(p,direction,connectionEpsilon,extent,glassBoundaries,hit) &&
       dot(hit.geometricNormal,direction)>0. && regionId(hit.materialId)==region)
        preferred=glassPlaneId(hit.triangle);
    return preferred;
}

float exitProbability(uint preferred,uint id){
    float count=float(material[glassTable()]);
    return preferred==0u?1./count:.125/count+(id==preferred?.875:0.);
}

bool sampleExit(vec3 p,uint region,float hero,vec3 direction,float extent,inout uint rng,out ExitPlane plane,out float pmf){
    uint preferred=preferredExit(p,region,direction,extent);
    uint id=preferred;
    if(preferred==0u || sample01(rng)<.125)id=samplePlane(material[glassTable()],rng);
    pmf=exitProbability(preferred,id);
    return readExit(p,region,hero,id,plane);
}

// The exterior direction is known when sampling the sky. For a finite
// endpoint the same scalar slab equation applies with the receiver at the
// start of the interior leg. The air slope is its unknown.
bool exitDirection(vec3 p,vec3 end,ExitPlane plane,out vec3 outside){
    GlassPair slab=GlassPair(p,plane.normal,plane.point,plane.normal,plane.optics,uvec2(0),plane.ior);
    return parallelSlabDirection(p,end,slab,outside);
}

struct ExitConnection {
    vec3 wi;
    float span;
    float scale,pdfScale;
};

bool connectExit(vec3 p,ExitPlane plane,vec3 outside,vec3 end,vec3 nl,bool sky,out ExitConnection edge){
    vec3 n=plane.normal;
    float eta=plane.ior,ct=dot(n,outside);
    if(ct<=1.e-6)return false;
    vec3 wi=-refract(-outside,n,1./eta);
    float ci=dot(n,wi);
    if(ci<=1.e-6)return false;
    float span=dot(plane.point-p,n)/ci;
    if(!reachesInterface(p,wi,span,n,plane.id))return false;
    vec3 q=p+span*wi;
    float transmission=interfaceTransmission(eta,1.,ci,ct);
    if(transmission<=0.)return false;
    edge.wi=wi;
    edge.span=span;
    if(sky){
        if(!openFogSegment(q,outside,sceneRayLimit(q)))return false;
        // The radiance eta^2 factor cancels the inverse solid-angle
        // Jacobian's eta^-2, leaving the projected cosine ratio.
        edge.scale=transmission*ct/ci*airToSky(q,outside);
        edge.pdfScale=eta*eta*ci/(ct*transmission);
    }else{
        float cosine=-dot(nl,outside);
        if(cosine<=0. || !openFogSegment(q,outside,distance(q,end)))return false;
        RayDifferential ray=RayDifferential(p,wi,mat2x3(0.),tangentFrame(wi));
        if(!intersectPlane(ray,plane.point,n) || !transmitAtPlane(ray,n,eta) ||
           !intersectPlane(ray,end,outside))return false;
        if(distance(ray.p,end)>connectionEpsilon+2.e-6*distance(p,end))return false;
        float area=abs(dot(cross(ray.dp[0],ray.dp[1]),ray.d));
        if(area<=1.e-12)return false;
        edge.scale=transmission*eta*eta*cosine*airTransmittance(q,outside,distance(q,end))/area;
        edge.pdfScale=area/(cosine*transmission);
    }
    return edge.scale>0.;
}

// Each proposal returns incident radiance before applying the surface
// response or the phase function. Exit proposals carry their transformed
// density only in the realtime MIS integrator.
struct InteriorSample {
    vec3 wi,radiance;
    float span,scale,lightPdf;
    bool exited;
    vec4 airFilter;
};

bool interiorLocal(vec3 p,vec3 normal,uint region,float hero,bool singleLayer,vec3 draws,
                   inout uint rng,out InteriorSample direct){
    EmitterPoint light;
    if(PRISM_EMITTER_WORD(3u)==0u || !sampleEmitter(p,normal,draws,light))return false;
    vec3 segment=light.p-p;
    float span=length(segment);
    if(span<=1.e-6)return false;
    vec3 direction=segment/span;
    float cosine=-dot(light.normal,direction);
    if(cosine>0. && !shadowBlocked(p,light.p,light.normal)){
        float pdf=light.areaPdf*span*span/cosine;
        direct=InteriorSample(direction,light.radiance,span,1./pdf,pdf,false,vec4(1));
        return true;
    }
    if(!singleLayer)return false;
    ExitPlane plane;
    float pmf;
    if(!sampleExit(p,region,hero,direction,span,rng,plane,pmf))return false;
    vec3 outside;
    ExitConnection edge;
    if(!exitDirection(p,light.p,plane,outside) ||
       !connectExit(p,plane,outside,light.p,light.normal,false,edge))return false;
    direct=InteriorSample(edge.wi,light.radiance,edge.span,edge.scale/(pmf*light.areaPdf),0.,true,vec4(1));
#ifdef PRISM_REALTIME
    direct.lightPdf=pmf*light.areaPdf*edge.pdfScale;
#endif
#ifdef PRISM_VOLUME_WALK
    vec3 q=p+edge.span*edge.wi;
    direct.airFilter=localAirTransmission(q,outside,distance(q,light.p),hero);
#endif
    return true;
}

int interiorProposals(uvec4 layers){
    // A single smooth exit to air is only possible with one active layer.
#ifdef PRISM_REFERENCE
    return 1;
#else
    if(layers.y!=0u || camera.skyScale<=0.)return 1;
#ifdef PRISM_SKY
    return 3;
#else
    return 2;
#endif
#endif
}

bool sampleInterior(vec3 p,vec3 normal,uvec4 layers,float hero,int proposal,vec3 draws,
                    inout uint rng,out InteriorSample direct){
    if(proposal==0){
#ifdef PRISM_REFERENCE
        const bool singleLayer=false;
#else
        bool singleLayer=layers.y==0u;
#endif
        return interiorLocal(p,normal,layers.x,hero,singleLayer,draws,rng,direct);
    }
    bool fromDisk=proposal==1;
    float pdf=1.;
    vec3 outside=fromDisk?sampleCelestialDisk(rng):sampleEnvironment(p,rng,pdf);
    if(fromDisk)pdf=diskPdf(outside);
    if(pdf<=0. || outside.y<=0.)return false;
    ExitPlane plane;
    float pmf;
    if(!sampleExit(p,layers.x,hero,outside,sceneRayLimit(p),rng,plane,pmf))return false;
    ExitConnection edge;
    if(!connectExit(p,plane,outside,vec3(0),vec3(0),true,edge))return false;
    vec3 q=p+edge.span*edge.wi;
    vec3 skyOrigin=q;
    vec4 airFilter=vec4(1);
#ifdef PRISM_VOLUME_WALK
    airFilter=localAirTransmission(q,outside,1.e30,hero,skyOrigin);
#endif
    vec3 incident=fromDisk?diskLight(skyOrigin,outside,false):skyLight(skyOrigin,outside,false);
    direct=InteriorSample(edge.wi,incident,edge.span,camera.skyScale*edge.scale/(pmf*pdf),0.,true,airFilter);
#ifdef PRISM_REALTIME
    direct.lightPdf=pmf*pdf*edge.pdfScale;
#endif
    return true;
}

void filterInterior(inout PathWeight w,vec3 p,uint region,InteriorSample direct){
#ifdef PRISM_VOLUME_WALK
    w.beta*=direct.airFilter;
#endif
#ifdef PRISM_SPECTRAL
    if(direct.exited && mediumDispersion(region)>0.)isolateHero(w);
#endif
    float span=densityLength(region,p,direct.wi,direct.span);
    absorbSegment(w,region,span);
    w.beta*=exp(-mediumScattering(region)*span);
}

vec3 interiorContribution(PathWeight w,vec3 p,uint region,InteriorSample direct,float pdf){
    float scale=direct.scale;
    if(direct.lightPdf>0. && pdf>0.)scale*=prismEmitterPowerWeight(direct.lightPdf,pdf);
    filterInterior(w,p,region,direct);
    return contribution(w,direct.radiance)*scale;
}
