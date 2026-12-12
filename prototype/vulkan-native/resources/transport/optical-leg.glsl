// A leg starts at the eye or a non-delta vertex. Its smooth interfaces
// are sampled in order and do not consume the diffuse/volume bounce budget.
// Remember the first direction and ordered supports only to disambiguate
// emitter hits from the explicit manifold proposals at the preceding vertex.
struct OpticalLeg {
    vec3 origin,direction;
    uvec4 planes;
    uint initialRegion;
    int count,interfaces;
    bool manifold;
};

uvec2 manifoldPartition(OpticalLeg leg){
    if(!leg.manifold)return uvec2(0);
    if(leg.count==2)return leg.planes.xy;
#ifdef PRISM_EXTENDED_GLASS
    if(leg.count==1)return uvec2(leg.planes.x,0u);
    if(leg.count==4 && twoPanes(material[glassTable()]))
        return uvec2(packPane(leg.planes.xy),packPane(leg.planes.zw));
#endif
    return uvec2(0);
}

// A plane tuple alone is insufficient: Newton can fail, or find another
// solution. Replay only the candidate the direct sampler can reconstruct.
// A finite light includes its area PDF. For the sky, the disk and dome
// share this multiplier but have different directional densities.
bool manifoldDensity(OpticalLeg leg,PathState state,Hit light,bool sky,out float density){
    density=0.;
#ifdef PRISM_REFERENCE
    return false;
#endif
    if(!leg.manifold || (sky && state.direction.y<=0.))return false;
    float source=sky?1.:lightAreaPdf(light.triangle,light.uv,light.point,leg.origin,state.prevNormal);
    if(source<=0.)return false;
    vec3 outside=state.direction;
    if(leg.initialRegion!=0u){
        ExitPlane plane;
        if(leg.count!=1 || !readExit(leg.origin,leg.initialRegion,state.throughput.hero,leg.planes.x,plane))return false;
        vec3 end=vec3(0),normal=vec3(0);
        if(!sky){
            end=light.point;
            normal=light.geometricNormal;
            if(!exitDirection(leg.origin,end,plane,outside))return false;
        }
        ExitConnection edge;
        if(!connectExit(leg.origin,plane,outside,end,normal,sky,edge) || dot(leg.direction,edge.wi)<=.999999)return false;
#ifdef PRISM_REALTIME
        vec3 chord=sky?outside:normalize(end-leg.origin);
        float extent=sky?sceneRayLimit(leg.origin):distance(end,leg.origin);
        if(!sky && dot(chord,normal)<0. && !shadowBlocked(leg.origin,end,normal))return false;
        uint preferred=preferredExit(leg.origin,leg.initialRegion,chord,extent);
        density=source*exitProbability(preferred,plane.id)*edge.pdfScale;
#endif
        return true;
    }
    uvec2 planes=manifoldPartition(leg);
    if(planes.x==0u)return false;
#ifdef PRISM_REALTIME
    float pmf=replayConnection(leg.origin,sky?outside:light.point,sky?vec3(0):light.geometricNormal,sky,planes);
    if(pmf<=0.)return false;
#endif
    vec3 wi;
    OpticalFilter beam=pathFilter(state.throughput);
    if(sky){
        vec3 end;
        if(!connectSpecularSky(leg.origin,outside,planes,wi,end,beam))return false;
    }else{
        if(!connectSpecularEmitter(leg.origin,light.point,light.geometricNormal,planes,wi,beam))
            return false;
    }
    if(dot(wi,leg.direction)<=.999999 || !any(greaterThan(beam.gain,vec4(0))))return false;
#ifdef PRISM_REALTIME
    density=source*pmf*beam.pdfScale;
#endif
    return true;
}

bool sampleBoundary(inout PathState state,Hit h,float span,inout OpticalLeg leg,inout uint rng){
    uvec4 before=state.layers;
    uvec4 after=crossedLayers(before,state.origin,state.direction,span,h.triangle,h.id,h.geometricNormal);
    if(after.x==mediumOverflow)return false;
    BoundaryEvent edge=boundaryEvent(state.direction,h.geometricNormal,before.x,after.x,state.throughput.hero);
#ifdef PRISM_SPECTRAL
    if(before.x!=after.x && (mediumDispersion(before.x)>0. || mediumDispersion(after.x)>0.))
        isolateHero(state.throughput);
#endif
    bool transmit=true;
    if(edge.eta!=1.){
        if(leg.interfaces>=PRISM_MAX_INTERFACES)return false;
        leg.interfaces++;
        // Fresnel sampling cancels the discrete lobe weights. Total
        // internal reflection cannot commit the proposed layer change.
        transmit=edge.transmission>0. && sample01(rng)<edge.transmission;
        if(transmit){
            state.throughput.beta*=edge.eta*edge.eta;
            state.etaScale/=edge.eta*edge.eta;
            state.cone.spread=min(2.,state.cone.spread*edge.spreadScale);
        }
    }
    if(transmit)state.layers=after;
    if(leg.manifold){
        // Only a front reflection, one pane or two disjoint panes have
        // matching direct strategies. Buried, nested and null events do not.
        bool fromAir=(leg.count&1)==0;
        bool pane=transmit && (fromAir ? before.x==0u && after.x!=0u : before.x!=0u && after.x==0u);
        bool mirror=!transmit && before.x==0u && leg.count==0;
        if(leg.initialRegion!=0u)
            leg.manifold=leg.count==0 && transmit && after.x==0u;
        else leg.manifold=leg.count<4 && (pane || mirror);
        if(leg.manifold)leg.planes[leg.count]=glassPlaneId(h.triangle);
    }
    leg.count++;
#ifdef PRISM_VOLUME_WALK
    // Even a lossless closed TIR orbit must be able to terminate.
    if(edge.eta!=1. && !surviveBounce(state.throughput,state.etaScale,leg.interfaces,hash(rng^uint(leg.count))))return false;
#endif
    state.direction=boundaryDirection(edge,state.direction,transmit);
    h.normal=transmit?-edge.normal:edge.normal;
    state.origin=surfaceOrigin(h);
    return true;
}

// Scalar scattering rate per block, spectrally varying absorption. The free
// flight density is sigma_s exp(-sigma_s t); only absorption remains in beta.
float scatteringDistance(float rate,inout uint rng){
    if(rate<=0.)return 1.e30;
    float u=sample01(rng);
    return (u<.001?u*(1.+u*(.5+u/3.)):-log(1.-u))/rate;
}

vec3 samplePhase(vec3 forward,float g,inout uint rng){
    float u=sample01(rng),phi=twoPi*sample01(rng);
    // Invert 1 - cos(theta) to avoid subtracting nearly equal squares
    // and dividing by g. This form includes isotropic scattering at g=0.
    float a=abs(g),ratio=(1.-a)/(1.-a+2.*a*u);
    float mu=clamp(1.-2.*ratio*ratio*(1.-u)*(1.+a*u),-1.,1.);
    if(g<0.)mu=-mu;
    return normalize(forward*mu+tangentFrame(forward)*vec2(cos(phi),sin(phi))*sqrt(max(0.,1.-mu*mu)));
}

void scatterPhase(inout PathState state,vec3 p,float g,inout uint rng){
    vec3 wi=samplePhase(state.direction,g,rng);
    state.prevBsdf=phaseHG(dot(state.direction,wi),g);
    state.prevNormal=vec3(0);
    state.origin=p;
    state.direction=wi;
    // Broad lobes rapidly lose directional coherence. Limit the spread
    // independently of the surface roughness model.
    state.cone.spread=min(2.,state.cone.spread+1.-abs(g));
}

bool scatterInVolume(inout PathState state,float span,int depth,uint seed){
    uint region=state.layers.x;
    float g=mediumAnisotropy(region);
    vec3 p=state.origin+span*state.direction;
    advanceCone(state.cone,span);
    bool continuation=depth<PRISM_MAX_BOUNCES;
#ifdef PRISM_VOLUME_WALK
    state.radiance+=volumeLighting(state,p,g,depth,seed);
#else
    uint lighting=hash(seed^0xb73e4825u);
    vec3 draws=sobol(seed,0xd74825a3u);
    for(int i=0;i<interiorProposals(state.layers);i++){
        InteriorSample direct;
        if(!sampleInterior(p,vec3(0),state.layers,state.throughput.hero,i,draws,lighting,direct))continue;
        float phase=phaseHG(dot(state.direction,direct.wi),g);
        state.radiance+=phase*interiorContribution(state.throughput,p,region,direct,continuation?phase:0.);
    }
#endif
    if(!continuation || !surviveBounce(state.throughput,state.etaScale,depth+1,seed))return false;
    uint rng=hash(seed^0xc926d31bu);
    scatterPhase(state,p,g,rng);
    return true;
}

const int endOfPath=0,surfaceOrSky=1,scatteredInVolume=2;

#ifdef PRISM_VOLUME_WALK
// Independent free flights in the exponential ground fog and the captured
// voxel cloud field. Taking the first collision gives the product of the
// two survival probabilities on every finite edge and on escape.
const float fogAnisotropy=.37;
const float cloudAnisotropy=.82;
const float cloudSingleScatterAlbedo=1.;

struct AirFlight {
    float extent;
    bool scatter,cloud;
};

AirFlight sampleAirFlight(vec3 p,vec3 d,bool hit,float span,uint seed){
    float extent=hit?span:1.e30;
    bool fog=false;
    if(nearGroundExtinction>0.){
        uint fogRng=hash(seed^0x6592b74au);
        float tau=scatteringDistance(1.,fogRng);
        float column=hit?fogOpticalDepth(p,d,span):airOpticalDepthToSky(p,d);
        fog=tau<column;
        if(fog)extent=interactionDistance(FogViewSegment(p,d,extent),tau);
    }
    vec2 interval=cloudInterval(p,d,extent);
    if(interval.x<interval.y){
        uint cloudRng=hash(seed^0x1586f0efu);
        float target=scatteringDistance(1.,cloudRng);
        for(int i=0;i<208 && interval.x<interval.y;i++){
            float start=interval.x;
            float cellTau=cloudStep(p,d,interval);
            if(target<cellTau)return AirFlight(mix(start,interval.x,target/cellTau),true,true);
            target-=cellTau;
        }
    }
    return AirFlight(extent,fog,false);
}

// Planetary air is integrated only up to the selected event or opaque
// endpoint. SkyView already includes the full atmosphere on an escape.
int sampleAir(inout PathState state,bool hit,float span,int depth,uint seed){
    vec3 origin=state.origin,direction=state.direction;
    AirFlight flight=sampleAirFlight(origin,direction,hit,span,seed);
    if(!flight.scatter && !hit)return surfaceOrSky;
    vec3 planet;
    vec3 sky=aerialPerspective(origin,direction,flight.extent,planet);
    state.radiance+=contribution(state.throughput,sky);
    attenuate(state.throughput,planet);
    if(!flight.scatter)return surfaceOrSky;
    vec3 p=origin+flight.extent*direction;
    float g=flight.cloud?cloudAnisotropy:fogAnisotropy;
    state.throughput.beta*=flight.cloud?cloudSingleScatterAlbedo:fogSingleScatterAlbedo;
    state.radiance+=volumeLighting(state,p,g,depth,seed);
    if(depth>=PRISM_MAX_BOUNCES || !surviveBounce(state.throughput,state.etaScale,depth+1,seed))return endOfPath;
    advanceCone(state.cone,flight.extent);
    uint rng=hash(seed^0x53718bf7u);
    scatterPhase(state,p,g,rng);
    return scatteredInVolume;
}
#endif

int followInterfaces(inout PathState state,inout CameraRay ray,inout OpticalLeg leg,
                     bool firstSample,int depth,uint seed){
    uint rng=hash(seed^0x7a4f627bu);
    // Null boundaries, including touching blocks of one continuous fluid,
    // never consume a specular bounce. A straight segment cannot cross
    // more distinct triangles than exist in the capture.
    uint straight=0u;
    for(int i=0;;i++){
        float span=ray.hit?distance(state.origin,ray.surface.point):sceneRayLimit(state.origin);
        uint region=state.layers.x;
        if(region==mediumOverflow)return endOfPath;
        if(region!=0u){
            float target=scatteringDistance(mediumScattering(region),rng),flight;
            float opticalDistance=densityLength(region,state.origin,state.direction,span,target,flight);
            absorbSegment(state.throughput,region,opticalDistance);
#ifdef PRISM_SPECTRAL
            if(!any(greaterThan(state.throughput.beta,vec4(0))))return endOfPath;
#else
            if(!any(greaterThan(state.throughput.beta.rgb,vec3(0))))return endOfPath;
#endif
            if(flight<span)
                return scatterInVolume(state,flight,depth,seed)?scatteredInVolume:endOfPath;
        }else{
            uint segmentSeed=i==0?seed:hash(seed^uint(i)*0x8d71c20bu);
#ifdef PRISM_VOLUME_WALK
            int event=sampleAir(state,ray.hit,span,depth,segmentSeed);
            if(event!=surfaceOrSky)return event;
#else
            integrateSegment(state,ray,span,firstSample && i==0,depth,segmentSeed);
#endif
        }
        if(!ray.hit || !opticalBoundary(ray.surface))return surfaceOrSky;
        if(++straight>PRISM_MESH_WORD(2u))return endOfPath;
        advanceCone(state.cone,span);
        int previous=leg.interfaces;
        if(!sampleBoundary(state,ray.surface,span,leg,rng))return endOfPath;
        if(previous!=leg.interfaces)straight=0u;
        ray.origin=state.origin;
        ray.direction=state.direction;
        ray.frontierTau=0.;
#if defined(PRISM_OPTICAL_MOTION) && !defined(PRISM_AREA)
        if(firstSample && depth==0 && reuseGuideHit(i,ray))continue;
#endif
        ray.hit=trace(ray.origin,ray.direction,sceneRayLimit(ray.origin),ray.surface);
    }
    return endOfPath;
}
