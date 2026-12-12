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
float skyDomePdf(vec3 d){
    if(d.y<=0.)return 0.;
#ifdef PRISM_SKY
    uint base=atmosphere(),w=material[base+4u],h=material[base+5u];
    uint index=min(h-1u,uint(d.y*float(h)))*w+min(w-1u,uint(skyLongitude(d)*float(w)));
    uint at=material[base+3u]+index;
    return (uintBitsToFloat(material[at+1u])-uintBitsToFloat(material[at]))*float(w*h)/twoPi;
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
    uint base=atmosphere(),w=material[base+4u],h=material[base+5u],table=material[base+3u];
    float pick=sample01(rng);
    uint lo=0u,hi=w*h;
    while(lo+1u<hi){
        uint mid=(lo+hi)/2u;
        if(uintBitsToFloat(material[table+mid])<=pick)lo=mid;
        else hi=mid;
    }
    u=(float(lo%w)+u)/float(w);
    v=(float(lo/w)+v)/float(h);
#endif
    float phi=twoPi*u,r=sqrt(max(0.,1.-v*v));
    vec3 d=vec3(r*cos(phi),v,r*sin(phi));
    return d;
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
