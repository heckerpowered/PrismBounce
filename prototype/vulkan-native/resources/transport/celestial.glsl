// Minecraft rotates the two bodies independently about X, then about Y
// by -90 degrees. Sky code 0 keeps the original fixed capture illumination.
const float skyTurn=6.283185307179586;
const vec3 solarIrradiance=vec3(1.52,1.34,1.08);
const float solarCap=.0000108; // 1 - cos(angular radius)
#ifndef PRISM_MOON_STRENGTH
#define PRISM_MOON_STRENGTH .015
#endif
#ifndef PRISM_MOON_CAP
#define PRISM_MOON_CAP .00023797292
#endif
const float moonCap=PRISM_MOON_CAP;
const vec3 fullMoonIrradiance=vec3(.88,1.03,1.30)*PRISM_MOON_STRENGTH;
uint skyCode(){
    uint code=(camera.samplesAndWitness>>16u)&0x7fffu;
    return code<=8u?code:0u;
}
vec3 orbitDirection(uint turn){
    float angle=float(turn)*(skyTurn/65536.);
    return vec3(-sin(angle),cos(angle),0.);
}
vec3 sunDirection(){
    if(skyCode()==0u)return normalize(vec3(-.5667,.7556,.3274));
    return orbitDirection(camera.orbitAngles&65535u);
}
vec3 moonDirection(){return orbitDirection(camera.orbitAngles>>16u);}
float illuminatedFraction(){
    // MoonPhase.index() runs from full to waning, new and then waxing.
    // These are the projected areas (1 + cos(phase angle)) / 2.
    const float areas[9]=float[9](0.,1.,.85355339,.5,.14644661,0.,.14644661,.5,.85355339);
    return areas[skyCode()];
}
vec3 moonIrradiance(){return fullMoonIrradiance*illuminatedFraction();}

// Airglow remains on a moonless night. No cloud samples participate in
// the source spectrum, illuminated fraction, disk geometry or sky proposal.
vec3 nightAir(){
    return vec3(.00055,.00085,.0016)*(1.-smoothstep(-.16,0.,sunDirection().y));
}
vec3 ambientTint(){
    return vec3(smoothstep(-.14,.24,sunDirection().y))+
        moonIrradiance()*smoothstep(-.07,.21,moonDirection().y)+3.*nightAir();
}

float capRadius(float cap){return sqrt(cap*(2.-cap));}
vec2 diskProbabilities(){
    float sunHeight=sunDirection().y,moonHeight=moonDirection().y;
    float sun=clamp(.5+.5*sunHeight/capRadius(solarCap),0.,1.);
    float moon=clamp(.5+.5*moonHeight/capRadius(moonCap),0.,1.)*
        PRISM_MOON_STRENGTH*illuminatedFraction();
    if(sun<=0.)return vec2(0,moon>0.?1.:0.);
    if(moon<=0.)return vec2(1,0);
    // Custom dimension timelines can bring both disks above the horizon.
    float p=clamp(sun/(sun+moon),.05,.95);
    return vec2(p,1.-p);
}

// Uniform solid angle via an equal-area disk. At each fixed y the lit
// chord is an affine contraction by the projected illuminated fraction.
// The Jacobian is constant, including for the thinnest crescents.
float waxingSide(){return skyCode()>5u?1.:-1.;}
vec3 sampleCelestialDisk(inout uint rng){
    vec2 probability=diskProbabilities();
    if(probability.x+probability.y==0.)return vec3(0,-1,0);
    bool lunar=probability.x<1. && (probability.x==0. || sample01(rng)>=probability.x);
    vec3 axis=lunar?moonDirection():sunDirection();
    float cap=lunar?moonCap:solarCap;
    float phi=skyTurn*sample01(rng);
    vec2 q=sqrt(sample01(rng))*vec2(cos(phi),sin(phi));
    vec3 right=vec3(0,0,1);
    if(lunar){
        float limb=sqrt(max(0.,1.-q.y*q.y));
        q.x=mix(waxingSide()*limb,q.x,illuminatedFraction());
    }else if(skyCode()==0u){
        right=normalize(cross(vec3(0,1,0),axis));
    }
    float cosine=1.-cap*dot(q,q);
    return axis*cosine+sqrt(cap*(1.+cosine))*(right*q.x+cross(right,axis)*q.y);
}

bool insideDisk(vec3 d,vec3 axis,float cap){
    vec3 delta=d-axis;
    return dot(delta,delta)<=2.*cap;
}
bool litMoon(vec3 d){
    float fraction=illuminatedFraction();
    vec3 axis=moonDirection();
    if(fraction<=0. || !insideDisk(d,axis,moonCap))return false;
    if(fraction==1.)return true;
    vec3 right=vec3(0,0,1);
    vec2 q=vec2(d.z,dot(d,cross(right,axis)))/sqrt(moonCap*(1.+dot(d,axis)));
    return waxingSide()*q.x>=(1.-2.*fraction)*sqrt(max(0.,1.-q.y*q.y));
}

// Both proposals live in solid angle, including overlapping disks. A
// direction below the horizon is a null draw; do not renormalize the cap.
float diskPdf(bool solar,bool lunar){
    if(!solar && !lunar)return 0.;
    vec2 probability=diskProbabilities();
    float pdf=solar?probability.x/(skyTurn*solarCap):0.;
    if(lunar)pdf+=probability.y/(skyTurn*moonCap*illuminatedFraction());
    return pdf;
}

float diskPdf(vec3 d){
    return d.y>0.?diskPdf(insideDisk(d,sunDirection(),solarCap),litMoon(d)):0.;
}

vec3 diskEmission(bool solar,bool lunar){
    vec3 L=vec3(0);
    if(solar)L+=solarIrradiance/(skyTurn*solarCap);
    if(lunar)L+=fullMoonIrradiance/(skyTurn*moonCap);
    return L;
}

vec3 diskRadiance(vec3 d,bool sampled){
    if(d.y<=0.)return vec3(0);
    bool solar=insideDisk(d,sunDirection(),solarCap),lunar=litMoon(d);
    vec3 L=diskEmission(solar,lunar);
    if(!sampled)return L;
    float pdf=diskPdf(solar,lunar);
    return pdf>0.?L/pdf:vec3(0);
}
