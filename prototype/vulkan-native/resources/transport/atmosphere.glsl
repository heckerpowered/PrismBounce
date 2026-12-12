uint atmosphere(){return material[transportTable()+1u];}
float altitudeKm(vec3 p){return max(0.,.001*(p.y-uintBitsToFloat(material[transportTable()+5u])));}

vec3 lookupRgb(uint data,uvec2 size,vec2 pos){
    pos=clamp(pos,vec2(0),vec2(size-1u));
    vec2 f=fract(pos);
    uvec2 low=uvec2(floor(pos));
    uint nextX=min(low.x+1u,size.x-1u);
    uint lo=data+3u*low.y*size.x,hi=data+3u*min(low.y+1u,size.y-1u)*size.x;
    return mix(mix(scenePoint(lo+3u*low.x),scenePoint(lo+3u*nextX),f.x),
               mix(scenePoint(hi+3u*low.x),scenePoint(hi+3u*nextX),f.x),f.y);
}
vec3 atmosphereLut(uint layer,float h,float sourceY){
    uint base=atmosphere();
    uvec2 size=uvec2(material[base+6u+2u*layer],material[base+7u+2u*layer]);
    return lookupRgb(material[base+layer],size,vec2(.5+.5*sourceY,sqrt(h*.01))*vec2(size-1u));
}
vec3 clearBeam(vec3 p,vec3 d){
#ifdef PRISM_ATMOSPHERE
    return atmosphereLut(0u,altitudeKm(p),d.y);
#else
    return vec3(1);
#endif
}

float skyLongitude(vec3 d){return dot(d.xz,d.xz)>0.?fract(atan(d.z,d.x)/skyTurn):0.;}

// A source-relative half dome represents the two mirror-image azimuths.
// Zenith is rotation invariant. The same basis is used for CDF inversion.
mat2 skyBasis(vec3 axis){
    vec2 x=dot(axis.xz,axis.xz)<1.e-12?vec2(1,0):normalize(axis.xz);
    return mat2(x,vec2(-x.y,x.x));
}
vec2 skyCoordinates(vec3 axis,vec3 d){
    vec2 azimuth=transpose(skyBasis(axis))*d.xz;
    float u=dot(azimuth,azimuth)>0.?atan(abs(azimuth.y),azimuth.x)*(2./skyTurn):0.;
    return clamp(vec2(u,d.y),vec2(0),vec2(1));
}
struct SkyLayers {uint lo,hi;float fraction;};
SkyLayers skyLayers(float y){
    uint base=atmosphere(),horizon=material[base+10u],steps=material[base+11u];
    float t=clamp(float(horizon)+float(steps)*sign(y)*sqrt(abs(y)),0.,float(horizon+steps));
    return SkyLayers(uint(t),min(uint(t)+1u,horizon+steps),fract(t));
}
vec3 skySlice(uint data,uvec2 size,vec2 pos,uint level,float blend){
    uint stride=3u*size.x*size.y;
    uint offset=data+level*stride;
    vec3 low=lookupRgb(offset,size,pos);
    if(blend<=0.)return low;
    return mix(low,lookupRgb(offset+stride,size,pos),blend);
}
vec3 scatteredSky(vec3 axis,vec3 irradiance,vec3 d,uint level,float altitudeBlend){
    if(axis.y<-.25 || irradiance.y<=0.)return vec3(0);
    uint base=atmosphere();
    uvec2 size=uvec2(material[base+4u],material[base+5u]);
    vec2 pos=skyCoordinates(axis,d)*vec2(size)-.5;
    SkyLayers layers=skyLayers(axis.y);
    uint data=material[base+2u],stride=18u*size.x*size.y;
    vec3 lo=skySlice(data+stride*layers.lo,size,pos,level,altitudeBlend);
    if(layers.fraction<=0.)return lo*irradiance;
    vec3 hi=skySlice(data+stride*layers.hi,size,pos,level,altitudeBlend);
    return mix(lo,hi,layers.fraction)*irradiance;
}
vec3 skyView(vec3 p,vec3 d){
    const float levels[6]=float[6](0.,.5,4.,16.,50.,100.);
    float h=min(100.,altitudeKm(p));
    uint i=0u;
    while(i<4u && h>levels[i+1u])i++;
    float f=(h-levels[i])/(levels[i+1u]-levels[i]);
    return scatteredSky(sunDirection(),solarIrradiance,d,i,f)+
           scatteredSky(moonDirection(),moonIrradiance(),d,i,f)+nightAir();
}

// Transmittance belongs to the view segment. Only in-scattering is
// additive in the illumination from the two sources.
vec3 scatteringSource(vec3 axis,vec3 irradiance,vec3 d,float r,float t,float h,
                      float localRadius,vec3 rayleigh,float mie){
    if(axis.y<-.25 || irradiance.y<=0.)return vec3(0);
    float mu=dot(axis,d);
    float phaseR=3.*(1.+mu*mu)/50.26548246;
    float phaseM=.36/(12.5663706*pow(max(1.64-1.6*mu,.001),1.5));
    float sourceY=(r*axis.y+t*mu)/localRadius;
    return irradiance*(atmosphereLut(0u,h,sourceY)*(rayleigh*phaseR+mie*phaseM)
                      +atmosphereLut(1u,h,sourceY)*(rayleigh+mie));
}

// Integrate the finite segment only. On an escape SkyView already covers
// the whole planetary column. Local ground fog is composed separately.
vec3 aerialPerspective(vec3 p,vec3 d,float lengthBlocks,out vec3 transmittance){
    transmittance=vec3(1);
    vec3 L=vec3(0);
#ifdef PRISM_ATMOSPHERE
    vec3 sun=sunDirection(),moon=moonDirection(),lunar=moonIrradiance();
    float r=6360.+altitudeKm(p);
    int samples=clamp(int(ceil(lengthBlocks/2000.)),1,24);
    float ds=lengthBlocks*.001/float(samples);
    for(int i=0;i<samples;i++){
        float t=(float(i)+.5)*ds;
        float localRadius=sqrt(max(0.,r*r+t*(2.*r*d.y+t)));
        float h=max(0.,localRadius-6360.);
        if(h>=100.)continue;
        vec3 R=vec3(.005802,.013558,.0331)*exp(-h*.125);
        float M=.003996*exp(-h/1.2);
        vec3 sigma=R+M/.9+vec3(.00065,.001881,.000085)*max(0.,1.-abs(h-25.)/15.);
        vec3 source=scatteringSource(sun,solarIrradiance,d,r,t,h,localRadius,R,M)
                   +scatteringSource(moon,lunar,d,r,t,h,localRadius,R,M);
        vec3 tStep=exp(-ds*sigma);
        L+=transmittance*source*(1.-tStep)/max(sigma,vec3(1.e-12));
        transmittance*=tStep;
    }
    L*=camera.skyScale;
#endif
    return L;
}
