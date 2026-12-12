const vec3 solarIrradiance=vec3(1.52,1.34,1.08);
const float solarCap=.0000108;
uint atmosphere(){return material[transportTable()+1u];}
float altitudeKm(vec3 p){return max(0.,.001*(p.y-uintBitsToFloat(material[transportTable()+5u])));}

vec3 lookupRgb(uint data,uvec2 size,vec2 pos,bool wrapX){
    pos.y=clamp(pos.y,0.,float(size.y-1u));
    if(!wrapX)pos.x=clamp(pos.x,0.,float(size.x-1u));
    vec2 f=fract(pos);
    uvec2 low=uvec2(floor(pos+vec2(size.x,0)));
    low.x%=size.x;
    uint nextX=wrapX?(low.x+1u)%size.x:min(low.x+1u,size.x-1u);
    uint lo=data+3u*low.y*size.x,hi=data+3u*min(low.y+1u,size.y-1u)*size.x;
    return mix(mix(scenePoint(lo+3u*low.x),scenePoint(lo+3u*nextX),f.x),
               mix(scenePoint(hi+3u*low.x),scenePoint(hi+3u*nextX),f.x),f.y);
}
vec3 atmosphereLut(uint layer,float h,float sunY){
    uint base=atmosphere();
    uvec2 size=uvec2(material[base+6u+2u*layer],material[base+7u+2u*layer]);
    return lookupRgb(material[base+layer],size,vec2(.5+.5*sunY,sqrt(h*.01))*vec2(size-1u),false);
}
vec3 sunlightAt(vec3 p,vec3 d){
#ifdef PRISM_ATMOSPHERE
    return solarIrradiance*atmosphereLut(0u,altitudeKm(p),d.y);
#else
    return solarIrradiance;
#endif
}
float skyLongitude(vec3 d){return dot(d.xz,d.xz)>0.?fract(atan(d.z,d.x)/6.28318530718):0.;}
vec3 skyView(vec3 p,vec3 d){
    uint base=atmosphere();
    uvec2 size=uvec2(material[base+4u],material[base+5u]);
    vec2 pos=vec2(skyLongitude(d),d.y)*vec2(size)-.5;
    const float levels[6]=float[6](0.,.5,4.,16.,50.,100.);
    float h=min(100.,altitudeKm(p));
    int i=0;
    while(i<4 && h>levels[i+1])i++;
    float f=(h-levels[i])/(levels[i+1]-levels[i]);
    uint stride=3u*size.x*size.y;
    uint offset=material[base+2u]+uint(i)*stride;
    return solarIrradiance*mix(lookupRgb(offset,size,pos,true),lookupRgb(offset+stride,size,pos,true),f);
}

// Integrate the finite segment only. On an escape SkyView already covers
// the whole planetary column. Local ground fog is composed separately.
vec3 aerialPerspective(vec3 p,vec3 d,float lengthBlocks,out vec3 transmittance){
    transmittance=vec3(1);
    vec3 L=vec3(0);
#ifdef PRISM_ATMOSPHERE
    vec3 sun=normalize(lightDirection);
    float mu=dot(sun,d);
    float phaseR=3.*(1.+mu*mu)/50.26548246;
    float phaseM=.36/(12.5663706*pow(1.64-1.6*mu,1.5));
    float r=6360.+altitudeKm(p);
    int samples=clamp(int(ceil(lengthBlocks/2000.)),1,24);
    float ds=lengthBlocks*.001/float(samples);
    for(int i=0;i<samples;i++){
        float t=(float(i)+.5)*ds;
        float localRadius=sqrt(max(0.,r*r+t*(2.*r*d.y+t)));
        float h=max(0.,localRadius-6360.);
        if(h>=100.)continue;
        float sunY=(r*sun.y+t*mu)/localRadius;
        vec3 R=vec3(.005802,.013558,.0331)*exp(-h*.125);
        float M=.003996*exp(-h/1.2);
        vec3 sigma=R+M/.9+vec3(.00065,.001881,.000085)*max(0.,1.-abs(h-25.)/15.);
        vec3 source=atmosphereLut(0u,h,sunY)*(R*phaseR+M*phaseM)+atmosphereLut(1u,h,sunY)*(R+M);
        vec3 tStep=exp(-ds*sigma);
        L+=transmittance*source*(1.-tStep)/max(sigma,vec3(1.e-12));
        transmittance*=tStep;
    }
    L*=solarIrradiance*camera.skyScale;
#endif
    return L;
}
