// Restrict scene-aware molecular scattering to the captured world. The
// incoming environment is the planetary solution at the far side, so the
// local segment is not added a second time by the sky lookup.
#ifdef PRISM_ATMOSPHERE
const vec3 molecularRates=vec3(.005802,.013558,.033100); // per km at sea level
const float aerosolExtinction=.00444; // per km, 90% scattering
const float rayleighScaleHeight=8000.,aerosolScaleHeight=1200.; // blocks

float seaLevel(){return uintBitsToFloat(material[transportTable()+5u]);}

vec2 localAirInterval(vec3 p,vec3 d,float extent){
    // Include offset surface origins. The ozone profile starts at 10 km
    // and remains part of the external planetary model.
    vec3 lo=scenePoint(transportTable()+10u)-1.;
    vec3 hi=scenePoint(transportTable()+13u)+1.;
    hi.y=min(hi.y,seaLevel()+10000.);
    float a=0.,b=extent;
    if(hi.y<=lo.y || !farSlab(p.x,d.x,lo.x,hi.x,a,b) ||
       !farSlab(p.y,d.y,lo.y,hi.y,a,b) || !farSlab(p.z,d.z,lo.z,hi.z,a,b))return vec2(0);
    return vec2(a,b);
}

vec2 localAirColumns(float height,float dy,float lengthBlocks){
    return .001*vec2(densityColumn(height,dy,lengthBlocks,rayleighScaleHeight),
                     densityColumn(height,dy,lengthBlocks,aerosolScaleHeight));
}

vec4 rayleighRates(float hero){
#ifdef PRISM_SPECTRAL
    if(hero>=0.){
        // Match the tabulated green coefficient at 550 nm.
        vec4 ratio=.55/(.38+.4*wavelengths(hero));
        vec4 square=ratio*ratio;
        return molecularRates.y*square*square;
    }
#endif
    return vec4(molecularRates,0.);
}
#endif

vec3 externalSkyOrigin(vec3 p,vec3 d){
#ifdef PRISM_ATMOSPHERE
    return p+localAirInterval(p,d,1.e30).y*d;
#else
    return p;
#endif
}

// Deterministic connections include the full extinction. Random walks
// instead use a density ratio at the sampled or surviving flight.
vec4 localAirTransmission(vec3 p,vec3 d,float extent,float hero,out vec3 outside){
    outside=p;
#ifdef PRISM_ATMOSPHERE
    vec2 interval=localAirInterval(p,d,extent);
    if(interval.y<=interval.x)return vec4(1);
    outside=p+interval.y*d;
    float height=p.y+interval.x*d.y-seaLevel();
    vec2 columns=localAirColumns(height,d.y,interval.y-interval.x);
    return exp(-rayleighRates(hero)*columns.x-aerosolExtinction*columns.y);
#else
    return vec4(1);
#endif
}

vec4 localAirTransmission(vec3 p,vec3 d,float extent,float hero){
    vec3 outside;
    return localAirTransmission(p,d,extent,hero,outside);
}
