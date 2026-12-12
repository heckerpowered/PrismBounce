// Density is per steradian in the exterior hemisphere. The portal branch is
// a mixture over all openings, including overlaps seen along the same ray.
struct Portal {vec3 corner,u,v;};
Portal readPortal(uint index){
    uint at=material[transportTable()+2u]+9u*index;
    return Portal(scenePoint(at),scenePoint(at+3u),scenePoint(at+6u));
}
float portalDensity(Portal a,vec3 point,vec3 d){
    vec3 n=cross(a.u,a.v),r=a.corner-point;
    float det=dot(n,d);
    if(abs(det)<1.e-9)return 0.;
    float distanceToPortal=dot(n,r)/det;
    if(distanceToPortal<=1.e-5)return 0.;
    vec3 delta=distanceToPortal*d-r;
    vec2 uv=vec2(dot(cross(delta,a.v),n),dot(cross(a.u,delta),n))/dot(n,n);
    if(any(lessThan(uv,vec2(0))) || any(greaterThan(uv,vec2(1))))return 0.;
    return distanceToPortal*distanceToPortal/abs(det);
}
#ifdef PRISM_SKY
// Choose a unit sky according to its integrated clear-sky brightness.
// Local portal and cloud visibility are independent of this distribution.
float skyEnergy(vec3 axis,vec3 irradiance){
    if(axis.y<-.25 || irradiance.y<=0.)return 0.;
    SkyLayers layers=skyLayers(axis.y);
    uint start=material[atmosphere()+12u];
    float mean=mix(uintBitsToFloat(material[start+layers.lo]),
                   uintBitsToFloat(material[start+layers.hi]),layers.fraction);
    return mean*dot(irradiance,vec3(.2126,.7152,.0722));
}
float solarSkyProbability(){
    float sun=skyEnergy(sunDirection(),solarIrradiance);
    float moon=skyEnergy(moonDirection(),moonIrradiance());
    return sun+moon<=1.e-9?-1.:sun/(sun+moon);
}
float skyCdf(uint data,uint stride,SkyLayers layers,uint index){
    float a=uintBitsToFloat(material[data+stride*layers.lo+index]);
    float b=uintBitsToFloat(material[data+stride*layers.hi+index]);
    return mix(a,b,layers.fraction);
}
float sourceSkyPdf(vec3 axis,vec3 d){
    uint base=atmosphere(),w=material[base+4u],h=material[base+5u],data=material[base+3u];
    uvec2 size=uvec2(w,h);
    uvec2 cell=min(size-1u,uvec2(skyCoordinates(axis,d)*vec2(size)));
    uint i=cell.y*w+cell.x,stride=1u+w*h;
    SkyLayers layers=skyLayers(axis.y);
    float probability=skyCdf(data,stride,layers,i+1u)-skyCdf(data,stride,layers,i);
    return max(0.,probability)*float(w*h)/twoPi;
}
#endif
float skyDomePdf(vec3 d){
    if(d.y<=0.)return 0.;
#ifdef PRISM_SKY
    float p=solarSkyProbability();
    if(p<0.)return 1./twoPi;
    float result=0.;
    if(p>0.)result+=p*sourceSkyPdf(sunDirection(),d);
    if(p<1.)result+=(1.-p)*sourceSkyPdf(moonDirection(),d);
    return result;
#else
    return 1./twoPi;
#endif
}
float environmentPdf(vec3 p,vec3 d){
    if(d.y<=0.)return 0.;
    float sky=skyDomePdf(d);
#ifdef PRISM_SKY
    uint count=material[transportTable()+3u];
    if(count==0u)return sky;
    float windows=0.;
    for(uint i=0u;i<count;i++)windows+=portalDensity(readPortal(i),p,d);
    return .5*(sky+windows/float(count));
#else
    return sky;
#endif
}
// Emission from infinity is independent of any one receiver's portals.
vec3 sampleSkyDome(float u,float v,inout uint rng){
#ifdef PRISM_SKY
    float p=solarSkyProbability();
    if(p>=0.){
        vec3 axis=sample01(rng)<p?sunDirection():moonDirection();
        SkyLayers layers=skyLayers(axis.y);
        uint base=atmosphere(),w=material[base+4u],h=material[base+5u],data=material[base+3u];
        float pick=sample01(rng);
        uint lo=0u,hi=w*h,stride=1u+hi;
        while(lo+1u<hi){
            uint mid=(lo+hi)/2u;
            if(skyCdf(data,stride,layers,mid)<=pick)lo=mid;
            else hi=mid;
        }
        // Each CDF bin represents two equal solid angles across the meridian.
        float side=u<.5?1.:-1.;
        float phi=.5*twoPi*(float(lo%w)+fract(2.*u))/float(w);
        float y=(float(lo/w)+v)/float(h);
        vec2 xz=skyBasis(axis)*vec2(cos(phi),side*sin(phi))*sqrt(max(0.,1.-y*y));
        return vec3(xz.x,y,xz.y);
    }
#endif
    float phi=twoPi*u,r=sqrt(max(0.,1.-v*v));
    return vec3(r*cos(phi),v,r*sin(phi));
}
vec3 sampleEnvironment(vec3 p,inout uint rng,out float pdf){
    float u=sample01(rng),v=sample01(rng);
#ifdef PRISM_SKY
    uint count=material[transportTable()+3u];
    if(count>0u && sample01(rng)<.5){
        Portal a=readPortal(min(count-1u,uint(sample01(rng)*float(count))));
        vec3 ray=a.corner+u*a.u+v*a.v-p;
        if(dot(ray,ray)<1.e-10){pdf=0.;return vec3(0);}
        vec3 d=normalize(ray);
        if(portalDensity(a,p,d)<=0.){pdf=0.;return d;}
        pdf=environmentPdf(p,d);
        return d;
    }
#endif
    vec3 d=sampleSkyDome(u,v,rng);
    pdf=environmentPdf(p,d);
    return d;
}
