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
// solution. Only cede this path when the same receiver can reconstruct it.
bool sampledByManifold(OpticalLeg leg,PathState state,Hit light,bool sky){
#ifdef PRISM_REFERENCE
    return false;
#endif
    if(!leg.manifold)return false;
    if(!sky && lightAreaPdf(light.triangle,light.uv,light.point,leg.origin,state.prevNormal)<=0.)return false;
    vec3 outside=state.direction;
    if(leg.initialRegion!=0u){
        ExitPlane plane;
        if(leg.count!=1 || !readExit(leg.origin,leg.initialRegion,state.throughput.hero,leg.planes.x,plane))return false;
        vec3 end=vec3(0),normal=vec3(0);
        if(sky){
            if(outside.y<=0.)return false;
        }else{
            end=light.point;
            normal=light.geometricNormal;
            if(!exitDirection(leg.origin,end,plane,outside))return false;
        }
        ExitConnection edge;
        return connectExit(leg.origin,plane,outside,end,normal,sky,edge) && dot(leg.direction,edge.wi)>.999999;
    }
    uvec2 planes=manifoldPartition(leg);
    if(planes.x==0u)return false;
    vec3 wi;
    OpticalFilter beam=pathFilter(state.throughput);
    if(sky){
        if(outside.y<=0.)return false;
        vec3 end;
        if(!connectSpecularSky(leg.origin,outside,planes,wi,end,beam))return false;
    }else{
        if(!connectSpecularEmitter(leg.origin,light.point,light.geometricNormal,planes,wi,beam))
            return false;
    }
    return dot(wi,leg.direction)>.999999 && any(greaterThan(beam.gain,vec4(0)));
}

bool sampleBoundary(inout PathState state,Hit h,float span,inout OpticalLeg leg,inout uint rng){
    uvec4 before=state.layers;
    uvec4 after=crossedLayers(before,state.origin,state.direction,span,h.triangle,h.id,h.geometricNormal);
    if(after.x==mediumOverflow)return false;
    vec3 n=dot(state.direction,h.geometricNormal)<0.?h.geometricNormal:-h.geometricNormal;
    float hero=state.throughput.hero;
    float n1=mediumIor(before.x,hero),n2=mediumIor(after.x,hero);
#ifdef PRISM_SPECTRAL
    if(before.x!=after.x && (mediumDispersion(before.x)>0. || mediumDispersion(after.x)>0.))
        isolateHero(state.throughput);
#endif
    bool transmit=true;
    vec3 next=state.direction;
    if(n1!=n2){
        if(leg.interfaces>=PRISM_MAX_INTERFACES)return false;
        leg.interfaces++;
        float eta=n1/n2;
        vec3 through=refract(state.direction,n,eta);
        float ci=max(0.,-dot(state.direction,n)),ct=-dot(through,n);
        // Sampling with the exact Fresnel probabilities cancels the
        // discrete lobe weights. TIR cannot commit the proposed layer change.
        transmit=ct>0. && sample01(rng)<interfaceTransmission(n1,n2,ci,ct);
        if(transmit){
            next=normalize(through);
            state.throughput.beta*=eta*eta;
            state.etaScale/=eta*eta;
            state.cone.spread=min(2.,state.cone.spread*eta*max(1.,ci/ct));
        }else next=normalize(reflect(state.direction,n));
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
#ifdef PRISM_REFERENCE
    // Even a lossless closed TIR orbit must be able to terminate.
    if(n1!=n2 && !surviveBounce(state.throughput,state.etaScale,leg.interfaces,hash(rng^uint(leg.count))))return false;
#endif
    state.direction=next;
    h.normal=transmit?-n:n;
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
    uint lighting=hash(seed^0xb73e4825u);
    vec3 draws=sobol(seed,0xd74825a3u);
    for(int i=0;i<interiorProposals(state.layers);i++){
        InteriorSample direct;
        if(!sampleInterior(p,vec3(0),state.layers,state.throughput.hero,i,draws,lighting,direct))continue;
        float phase=phaseHG(dot(state.direction,direct.wi),g);
        state.radiance+=phase*interiorContribution(state.throughput,p,region,direct,continuation?phase:0.);
    }
    if(!continuation || !surviveBounce(state.throughput,state.etaScale,depth+1,seed))return false;
    uint rng=hash(seed^0xc926d31bu);
    scatterPhase(state,p,g,rng);
    return true;
}

const int endOfPath=0,surfaceOrSky=1,scatteredInVolume=2;

#ifdef PRISM_REFERENCE
const float fogAnisotropy=.37;

float airOpticalSample(uint seed){
    uint rng=hash(seed^0x6592b74au);
    return scatteringDistance(1.,rng);
}

// The reference proposal always samples a straight, visible endpoint.
// Its ordinary continuation has the same phase PDF on a hit or escape.
vec3 fogDirect(PathWeight w,vec3 p,vec3 forward,bool continuation,uint seed){
    uint rng=hash(seed^0x12e987bfu);
    vec3 light=vec3(0);
    if(camera.skyScale>0.){
        vec3 wi;
        vec3 disk=sampleCelestialDisk(rng);
        vec3 diskValue=evaluateDistant(p,disk,true,uvec2(0),wi);
        float diskPhase=phaseHG(dot(forward,disk),fogAnisotropy);
        float diskMis=continuation?prismEmitterPowerWeight(1.,diskRelativePdf(disk,diskPhase)):1.;
        light+=contribution(w,diskValue)*(diskPhase*diskMis);
#ifdef PRISM_SKY
        float pdf;
        vec3 sky=sampleEnvironment(p,rng,pdf);
        if(pdf>0.){
            float phase=phaseHG(dot(forward,sky),fogAnisotropy);
            float mis=continuation?prismEmitterPowerWeight(pdf,phase):1.;
            vec3 radiance=evaluateDistant(p,sky,false,uvec2(0),wi);
            light+=contribution(w,radiance)*(phase*mis/pdf);
        }
#endif
    }
    EmitterPoint emitter;
    if(!sampleEmitter(p,vec3(0),sobol(seed,0x4ed134b5u),emitter))return light;
    vec3 d=emitter.p-p;
    float span=length(d);
    if(span<=1.e-6)return light;
    vec3 wi=d/span;
    float cosine=-dot(wi,emitter.normal);
    if(cosine<=0. || shadowBlocked(p,emitter.p,emitter.normal))return light;
    float pdf=emitter.areaPdf*span*span/cosine;
    float phase=phaseHG(dot(forward,wi),fogAnisotropy);
    float mis=continuation?prismEmitterPowerWeight(pdf,phase):1.;
    vec3 planet;
    aerialPerspective(p,wi,span,planet);
    attenuate(w,planet);
    return light+contribution(w,emitter.radiance)*(phase*mis*airTransmittance(p,wi,span)/pdf);
}

// Invert the integrated exponential height profile. Survival already
// supplies Beer attenuation. Adding fogBetween() here would count both
// extinction and single scattering twice. Planetary air stays separate.
int sampleAir(inout PathState state,bool hit,float span,int depth,uint seed){
    vec3 origin=state.origin,direction=state.direction;
    float tau=airOpticalSample(seed);
    FogViewSegment view=FogViewSegment(origin,direction,hit?span:1.e12);
    bool scatter=tau<fogOpticalDepth(origin,direction,view.extent);
    if(!scatter && !hit)return surfaceOrSky;
    float extent=scatter?interactionDistance(view,tau):span;
    vec3 planet;
    vec3 sky=aerialPerspective(origin,direction,extent,planet);
    state.radiance+=contribution(state.throughput,sky);
    attenuate(state.throughput,planet);
    if(!scatter)return surfaceOrSky;
    vec3 p=origin+extent*direction;
    state.throughput.beta*=fogSingleScatterAlbedo;
    bool continuation=depth<PRISM_MAX_BOUNCES;
    state.radiance+=fogDirect(state.throughput,p,direction,continuation,seed);
    if(!continuation || !surviveBounce(state.throughput,state.etaScale,depth+1,seed))return endOfPath;
    advanceCone(state.cone,extent);
    uint rng=hash(seed^0x53718bf7u);
    scatterPhase(state,p,fogAnisotropy,rng);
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
            if(flight<span)
                return scatterInVolume(state,flight,depth,seed)?scatteredInVolume:endOfPath;
        }else{
            uint segmentSeed=i==0?seed:hash(seed^uint(i)*0x8d71c20bu);
#ifdef PRISM_REFERENCE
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
        ray.hit=trace(ray.origin,ray.direction,sceneRayLimit(ray.origin),ray.surface);
    }
    return endOfPath;
}
