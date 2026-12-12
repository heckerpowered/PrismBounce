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
