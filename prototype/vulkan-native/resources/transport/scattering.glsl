// Scalar scattering rate per block, spectrally varying absorption. The free
// flight density is sigma_s exp(-sigma_s t); only absorption remains in beta.
float scatteringDistance(float rate,inout uint rng){
    if(rate<=0.)return 1.e30;
    float u=sample01(rng);
    return (u<.001?u*(1.+u*(.5+u/3.)):-log(1.-u))/rate;
}

vec3 samplePhase(vec3 forward,VolumePhase phase,inout uint rng){
    float u=sample01(rng),phi=twoPi*sample01(rng);
    float mu;
    if(phase.rayleigh){
        // Invert F(mu)=(mu^3+3*mu+4)/8 for unpolarized Rayleigh scattering.
        mu=clamp(2.*sinh(asinh(4.*u-2.)/3.),-1.,1.);
    }else{
        // Invert 1 - cos(theta) to avoid subtracting nearly equal squares
        // and dividing by g. This includes isotropic scattering at g=0.
        float a=abs(phase.g),ratio=(1.-a)/(1.-a+2.*a*u);
        mu=clamp(1.-2.*ratio*ratio*(1.-u)*(1.+a*u),-1.,1.);
        if(phase.g<0.)mu=-mu;
    }
    return normalize(forward*mu+tangentFrame(forward)*vec2(cos(phi),sin(phi))*sqrt(max(0.,1.-mu*mu)));
}

void scatterPhase(inout PathState state,vec3 p,VolumePhase phase,inout uint rng){
    vec3 wi=samplePhase(state.direction,phase,rng);
    state.prevBsdf=phaseDensity(phase,dot(state.direction,wi));
    state.prevNormal=vec3(0);
    state.origin=p;
    state.direction=wi;
    state.cone.spread=min(2.,state.cone.spread+1.-abs(phase.g));
}

const int endOfPath=0,surfaceOrSky=1,scatteredInVolume=2;

#ifdef PRISM_VOLUME_WALK
const int noCollision=0,fogCollision=1,cloudCollision=2,rayleighCollision=3,aerosolCollision=4;
struct AirFlight {
    float extent;
    int kind;
    float molecularColumnKm;
};

#ifdef PRISM_ATMOSPHERE
// The RGB extinction mixture proposes one Rayleigh distance. Aerosol
// extinction is achromatic and its no-event factor cancels separately.
void sampleLocalAir(vec3 p,vec3 d,uint seed,inout AirFlight flight){
    vec2 interval=localAirInterval(p,d,flight.extent);
    if(interval.x>=interval.y)return;
    float height=p.y+interval.x*d.y-seaLevel(),span=interval.y-interval.x;
    vec2 column=localAirColumns(height,d.y,span);
    uint rng=hash(seed^0xe83f109bu);
    int channel=min(2,int(3.*sample01(rng)));
    float r=scatteringDistance(molecularRates[channel],rng);
    float m=scatteringDistance(aerosolExtinction,rng);
    flight.molecularColumnKm=column.x;
    if(r<column.x){
        flight.extent=interval.x+columnDistance(height,d.y,span,1000.*r,rayleighScaleHeight);
        flight.kind=rayleighCollision;
        flight.molecularColumnKm=r;
    }
    if(m<column.y){
        float distanceInAir=columnDistance(height,d.y,span,1000.*m,aerosolScaleHeight);
        if(interval.x+distanceInAir<flight.extent){
            flight.extent=interval.x+distanceInAir;
            flight.kind=aerosolCollision;
            flight.molecularColumnKm=.001*densityColumn(height,d.y,distanceInAir,rayleighScaleHeight);
        }
    }
}
#endif

// Divide each channel by the mixture's marginal survival probability,
// or by its marginal collision density when the Rayleigh flight wins.
// The common density profile cancels at a collision. Use the same RGB
// proposal even for a wavelength packet or the RGB diffusion estimator.
vec4 molecularWeight(AirFlight flight,float hero){
#ifdef PRISM_ATMOSPHERE
    bool collision=flight.kind==rayleighCollision;
    if(!collision && flight.molecularColumnKm==0.)return vec4(1);
    vec3 proposal=exp(-molecularRates*flight.molecularColumnKm);
    if(collision)proposal*=molecularRates;
    float pdf=dot(proposal,vec3(1./3.));
#ifdef PRISM_SPECTRAL
    if(hero>=0.){
        vec4 rates=rayleighRates(hero);
        vec4 target=exp(-rates*flight.molecularColumnKm);
        if(collision)target*=rates;
        return target/pdf;
    }
#endif
    return vec4(proposal/pdf,1.);
#else
    return vec4(1);
#endif
}

AirFlight sampleAirFlight(vec3 p,vec3 d,bool hit,float span,uint seed){
    AirFlight flight=AirFlight(hit?span:1.e30,noCollision,0.);
    if(nearGroundExtinction>0.){
        uint fogRng=hash(seed^0x6592b74au);
        float tau=scatteringDistance(1.,fogRng);
        float column=hit?fogOpticalDepth(p,d,span):airOpticalDepthToSky(p,d);
        if(tau<column){
            flight.extent=interactionDistance(FogViewSegment(p,d,flight.extent),tau);
            flight.kind=fogCollision;
        }
    }
    vec2 interval=cloudInterval(p,d,flight.extent);
    if(interval.x<interval.y){
        uint cloudRng=hash(seed^0x1586f0efu);
        float target=scatteringDistance(1.,cloudRng);
        CloudTraversal grid=beginCloud(p,d,interval.x);
        while(interval.x<interval.y){
            float start=interval.x;
            float cellTau=cloudStep(grid,interval);
            if(target<cellTau){
                flight.extent=mix(start,interval.x,target/cellTau);
                flight.kind=cloudCollision;
                break;
            }
            target-=cellTau;
        }
    }
#ifdef PRISM_ATMOSPHERE
    sampleLocalAir(p,d,seed,flight);
#endif
    return flight;
}

int sampleAir(inout PathState state,bool hit,float span,int depth,uint seed){
    vec3 origin=state.origin,direction=state.direction;
    AirFlight flight=sampleAirFlight(origin,direction,hit,span,seed);
    state.throughput.beta*=molecularWeight(flight,state.throughput.hero);
    if(flight.kind==noCollision)return surfaceOrSky;
    vec3 p=origin+flight.extent*direction;
    VolumePhase phase;
    if(flight.kind==fogCollision){
        state.throughput.beta*=fogSingleScatterAlbedo;
        phase=VolumePhase(.37,false);
    }else if(flight.kind==cloudCollision){
        phase=VolumePhase(.82,false);
    }else if(flight.kind==aerosolCollision){
        state.throughput.beta*=.9;
        phase=VolumePhase(.8,false);
    }else phase=VolumePhase(0.,true);
    sampleVolumeLighting(state,p,phase,depth,seed);
    if(depth>=PRISM_MAX_BOUNCES || !surviveBounce(state.throughput,state.etaScale,depth+1,seed))return endOfPath;
    advanceCone(state.cone,flight.extent);
    uint rng=hash(seed^0x53718bf7u);
    scatterPhase(state,p,phase,rng);
    return scatteredInVolume;
}
#endif
