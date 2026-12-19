#ifdef PRISM_REALTIME
// Maximize the signed projection over a whole bounding box. Pad the plane
// test so that an uncertain grazing support always keeps its probability.
bool reachesHemisphere(vec3 p,vec3 n,vec3 lo,vec3 hi){
    vec3 corner=mix(lo,hi,greaterThanEqual(n,vec3(0)));
    vec3 error=vec3(connectionEpsilon)+2.e-6*max(abs(p),abs(corner));
    return dot(n,corner-p)>=-dot(abs(n),error);
}

bool possibleBend(vec3 p,vec3 n){
#ifdef PRISM_CHORD
    uint at=supportBounds(material[glassTable()]);
    return reachesHemisphere(p,n,scenePoint(at),scenePoint(at+3u));
#else
    return false;
#endif
}
#endif

// Components are local emitters, the solar/lunar disks, and sky. The
// reference samples all available families. The realtime profile reserves
// a disk sample at the first vertex, then draws one of the remaining
// families. All subsequent vertices have one draw in total.
vec3 lightRates(vec3 p,vec3 n,uvec4 layers,int depth,uvec4 prior){
    bool exterior=layers.y==0u && camera.skyScale>0.;
#ifdef PRISM_REFERENCE
    // There is no explicit exit strategy on the reference walk.
    exterior=exterior && layers.x==0u;
#endif
    uint root=material[lightTable()];
    if(root==0u && !exterior)return vec3(0);
    vec3 enabled=vec3(0);
    if(root!=0u)enabled.x=1.;
    vec2 disks=vec2(0);
    if(exterior){
        disks=diskProbabilities();
        if(any(greaterThan(disks,vec2(0))))enabled.y=1.;
#ifdef PRISM_SKY
        enabled.z=1.;
#endif
    }
#ifdef PRISM_REALTIME
    // An opaque surface can exclude a whole light family only if the
    // optical bounds cannot provide a reflection or refraction into view.
    if(dot(n,n)>0. && !possibleBend(p,n)){
        if(root!=0u && !reachesHemisphere(p,n,scenePoint(root),scenePoint(root+4u)))enabled.x=0.;
        if(enabled.y>0.){
            bool sun=disks.x>0. && dot(n,sunDirection())>=-capRadius(solarCap)-1.e-6;
            bool moon=disks.y>0. && dot(n,moonDirection())>=-capRadius(moonCap)-1.e-6;
            if(!sun && !moon)enabled.y=0.;
        }
        if(n.y<0. && n.x==0. && n.z==0.)enabled.z=0.;
    }
    float fixedDisk=depth==0?enabled.y:0.;
    enabled.y-=fixedDisk;
    float count=dot(enabled,vec3(1));
    if(count>1.){
        // Flux and directions predict the relative importance only. Every
        // available source retains support behind a portal or refractor.
        vec3 score=vec3(0);
        if(enabled.x>0.)score.x=lightImportance(root,p,n);
        if(enabled.y>0.){
            vec3 sun=sunDirection(),moon=moonDirection();
            bool phase=dot(n,n)==0.;
            float day=sun.y>0.?solarIrradiance.y*(phase?1.:max(0.,dot(sun,n))):0.;
            float night=moon.y>0.?moonIrradiance().y*(phase?1.:max(0.,dot(moon,n))):0.;
            score.y=camera.skyScale*(day+night);
        }
        if(enabled.z>0.)score.z=camera.skyScale*ambientTint().y*(.5+.5*n.y);
        float total=dot(score,vec3(1));
        vec3 uniformRates=enabled/count;
        vec3 prediction=total>0.?score/total:uniformRates;
#ifdef PRISM_GUIDE_CELLS
        // At the primary vertex disk sampling has a separate stratum.
        // Learn the relative payoff of local lights versus the sky only.
        if(prior.y>0u && enabled.x>0. && enabled.z>0.){
            vec3 learned=vec3(float(prior.z),0.,float(prior.w));
            float mass=learned.x+learned.z;
            if(mass>0.)prediction=mix(prediction,learned/mass,guideConfidence(prior.y));
        }
#endif
        enabled=mix(prediction,uniformRates,.25);
    }
    enabled.y+=fixedDisk;
#endif
    return enabled;
}

vec3 selectLights(vec3 rates,uint seed){
#ifdef PRISM_REALTIME
    uint rng=hash(seed^0x247b623du);
    float u=sample01(rng);
    vec3 selected=vec3(0);
    for(int i=0;i<3;i++){
        if(rates[i]==1.)selected[i]=1.;
        else if(rates[i]>0.){
            if(u>=0. && u<rates[i])selected[i]=rates[i];
            u-=rates[i];
        }
    }
    return selected;
#else
    return rates;
#endif
}

bool sampleAirLight(inout PathWeight w,vec3 p,vec3 normal,int family,vec3 draws,
                    uint rng,out DirectSample direct){
    if(family==0){
        EmitterPoint light;
        if(!sampleEmitter(p,normal,draws,light))return false;
        return connectEmitter(w,p,normal,light,rng,direct);
    }
    bool fromDisk=family==1;
    float pdf;
    vec3 outside;
    if(fromDisk){
        outside=sampleCelestialDisk(rng);
        pdf=diskPdf(outside);
    }else outside=sampleEnvironment(p,rng,pdf);
    if(pdf<=0. || outside.y<=0.)return false;
    float pmf=1.;
    uvec2 planes=uvec2(0);
    bool allowStraight=dot(normal,normal)==0. || dot(normal,outside)>0.;
#ifdef PRISM_CHORD
    if(!selectConnection(p,outside,vec3(0),true,allowStraight,rng,planes,pmf))return false;
    const bool straightVisible=true;
#else
    const bool straightVisible=false;
#endif
    if(planes.x==0u && !allowStraight)return false;
    vec3 wi;
    OpticalFilter beam=pathFilter(w);
    vec3 incident=distantIncident(p,outside,fromDisk,planes,straightVisible,wi,beam);
    if(!any(greaterThan(incident,vec3(0))))return false;
    incident=filterIncident(w,beam,incident);
    direct=DirectSample(wi,incident,1./(pmf*pdf),pmf*pdf*beam.pdfScale);
    return true;
}

// Share all light proposals between phase and surface events. For a
// straight path, compare rate * conditional PDF with the continuation
// density. A delta chain also accounts for the optical Jacobian and
// the probability of continuing through its exact Fresnel events.
void sampleDirectLighting(inout PathState state,vec3 p,SurfaceBsdf b,bool volume,VolumePhase medium,int depth,
                          vec3 draws,uint seed){
    vec3 n=volume?vec3(0):b.n;
    uvec4 prior=uvec4(0);
#ifdef PRISM_GUIDE_CELLS
    if(!volume)prior=selectGuide(p,n,state.layers.x,depth);
#endif
    // Preserve every family's marginal probability before drawing a subset.
    // The continued ray can hit a source we did not explicitly sample.
    state.prevLightRates=lightRates(p,n,state.layers,depth,prior);
    if(!any(greaterThan(state.prevLightRates,vec3(0))))return;
    vec3 rates=selectLights(state.prevLightRates,seed);
    vec3 result=vec3(0);
    for(int i=0;i<3;i++){
        float rate=rates[i];
        if(rate<=0.)continue;
        uint rng=hash(seed^(0x1fa29b35u+uint(i)*0xe951acfdu));
        PathWeight w=state.throughput;
        DirectSample direct;
#ifdef PRISM_MEDIA
        if(state.layers.x!=0u){
            InteriorSample inside;
            if(!sampleInterior(p,n,state.layers,w.hero,i,draws,rng,inside))continue;
            filterInterior(w,p,state.layers.x,inside);
            direct=DirectSample(inside.wi,inside.radiance,inside.scale,inside.lightPdf);
        }else
#endif
        if(!sampleAirLight(w,p,n,i,draws,rng,direct))continue;
        float phase=volume?phaseDensity(medium,dot(state.direction,direct.wi)):1.;
        float weight=direct.scale/rate;
        if(depth<PRISM_MAX_BOUNCES && direct.lightPdf>0.){
            float competitor=volume?phase:continuationPdf(p,b,direct.wi);
            weight*=prismEmitterPowerWeight(rate*direct.lightPdf,competitor);
        }
        if(!volume)scatterWeight(w,b,direct.wi);
        vec3 estimate=contribution(w,direct.radiance)*(phase*weight);
#ifdef PRISM_GUIDE_CELLS
        if(!volume && depth==0 && i!=1)directMass[i/2]=trainingMass(estimate);
#endif
        result+=estimate;
    }
    state.radiance+=result;
}

void sampleVolumeLighting(inout PathState state,vec3 p,VolumePhase medium,int depth,uint seed){
    SurfaceBsdf unused=diffuseOnly(vec3(0),vec3(0),vec3(0),0.);
    // Volume events already have a path-specific random seed. They have
    // no shared progressive Sobol index across pixels.
    uint rng=hash(seed^0x4ed134b5u);
    vec3 draws;
    draws.x=sample01(rng);
    draws.y=sample01(rng);
    draws.z=sample01(rng);
    sampleDirectLighting(state,p,unused,true,medium,depth,draws,seed);
}

// The two distant components have different conditional densities. Keep
// them separate through spectral conversion as well as MIS. A camera ray
// or a chain with no light-side strategy has zero competing density.
vec3 escapedWalk(PathState state,vec3 receiver,float connectionDensity){
    vec3 d=state.direction;
    float skyWeight=1.;
#ifdef PRISM_SKY
    if(connectionDensity>0. && state.prevLightRates.z>0.){
        float pdf=state.prevLightRates.z*environmentPdf(receiver,d);
        if(pdf>0.)skyWeight=prismEmitterPowerWeight(state.prevBsdf,connectionDensity*pdf);
    }
#endif
    vec3 skyOrigin=externalSkyOrigin(state.origin,d);
    vec3 result=skyWeight*contribution(state.throughput,skyLight(skyOrigin,d,false));
    bool solar=insideDisk(d,sunDirection(),solarCap),lunar=litMoon(d);
    if(solar || lunar){
        float diskWeight=1.;
        if(connectionDensity>0. && state.prevLightRates.y>0.){
            float pdf=state.prevLightRates.y*diskPdf(solar,lunar);
            if(pdf>0.)diskWeight=prismEmitterPowerWeight(state.prevBsdf,connectionDensity*pdf);
        }
        vec3 disk=diskEmission(solar,lunar)*clearBeam(skyOrigin,d);
        result+=diskWeight*contribution(state.throughput,disk);
    }
    return camera.skyScale*result;
}
