// Isotropic GGX, height-correlated Smith masking and Schlick Fresnel.
// The two lobes share one solid-angle PDF for light MIS and path replay.
float ggxAlpha(SurfaceBsdf b){
    // Keep a finite lobe for an authored mirror. Delta refraction belongs
    // to the separate, smooth-interface manifold estimator.
    return max(.0025,b.roughness*b.roughness);
}
float ggxDistribution(vec3 n,vec3 h,float alpha){
    vec3 tangent=cross(n,h);
    float z=alpha*dot(n,h);
    float d=alpha/(dot(tangent,tangent)+z*z);
    return invPi*d*d;
}
float smithRoot(float cosine,float alpha){
    return sqrt(mix(alpha*alpha,1.,cosine*cosine));
}
float fresnelPower(float cosine){
    float x=1.-clamp(cosine,0.,1.);
    return x*x*x*x*x;
}
float specularProbability(SurfaceBsdf b){
    float f=max(b.f0.r,max(b.f0.g,b.f0.b));
    if(f<=0.)return 0.;
    if(b.metallic>=1.)return 1.;
    f=mix(f,1.,fresnelPower(dot(b.wo,b.shadingNormal)));
    float diffuseEnergy=max(b.rho.r,max(b.rho.g,b.rho.b))*(1.-f);
    return clamp(f/(f+diffuseEnergy),.08,.95);
}

float ggxPdf(SurfaceBsdf b,vec3 wi){
    float co=dot(b.shadingNormal,b.wo);
    float alpha=ggxAlpha(b);
    // The reflection Jacobian cancels the projected half-vector factor
    // of the visible-normal density. Below-horizon draws are null events.
    float d=ggxDistribution(b.shadingNormal,normalize(wi+b.wo),alpha);
    return .5*d/(co+smithRoot(co,alpha));
}
void scatterCone(inout RayCone cone,SurfaceBsdf b,vec3 wi){
#ifdef PRISM_RAY_CONE
    // Condition the footprint on the outgoing ray. A smooth dielectric can
    // reflect a sharp image even when most of its samples hit the substrate.
    // Use the same estimate on replay, where the original lobe is unknown.
    float p=specularProbability(b);
    if(p>0. && p<1. && dot(wi,b.shadingNormal)>0.){
        float specular=p*ggxPdf(b,wi);
        p=specular/max(1.e-16,specular+(1.-p)*diffusePdf(b,wi));
    }
    float spread=mix(.5+.5*b.roughness,min(1.,2.*ggxAlpha(b)),p);
    cone.spread=min(2.,cone.spread+spread);
#endif
}

// Return the full reflection response times the incident projected cosine.
// Attenuate the substrate on both crossings of the dielectric interface.
vec4 surfaceResponse(SurfaceBsdf b,vec3 wi,vec4 rho,vec4 f0){
    if(dot(b.n,wi)<=0.)return vec4(0);
    vec3 n=b.shadingNormal;
    float ci=dot(n,wi),co=dot(n,b.wo);
    if(ci<=0. || co<=0.)return vec4(0);
    vec4 base=diffuseResponse(b,wi,rho);
    if(!any(greaterThan(b.f0,vec3(0))))return base;
    vec3 h=normalize(wi+b.wo);
    float alpha=ggxAlpha(b);
    float d=ggxDistribution(n,h,alpha);
    float visibility=.5/(co*smithRoot(ci,alpha)+ci*smithRoot(co,alpha));
    vec4 fresnel=mix(f0,vec4(1),fresnelPower(dot(wi,h)));
    vec4 transmission=(1.-f0)*(1.-f0)*(1.-fresnelPower(ci))*(1.-fresnelPower(co));
    return base*transmission+fresnel*(ci*d*visibility);
}

vec3 reflected(SurfaceBsdf b,vec3 wi){
    return surfaceResponse(b,wi,vec4(b.rho,0),vec4(b.f0,0)).rgb;
}
void scatterWeight(inout PathWeight w,SurfaceBsdf b,vec3 wi){
#ifdef PRISM_SPECTRAL
    w.beta*=surfaceResponse(b,wi,upsample(b.rho,w.hero),upsample(b.f0,w.hero));
#else
    w.beta.rgb*=reflected(b,wi);
#endif
}
vec3 illuminate(PathWeight w,SurfaceBsdf b,vec3 wi,vec3 incident){
#if SHARC_UPDATE || defined(PASS_VISIBILITY)
    return reflected(b,wi)*incident;
#else
    scatterWeight(w,b,wi);
    return contribution(w,incident);
#endif
}

// Stretch the view to the unit hemisphere, sample its visible projected
// disk, then map the sampled normal back to the GGX ellipsoid (Heitz 2018).
vec3 sampleGgx(SurfaceBsdf b,vec2 u){
    float alpha=ggxAlpha(b);
    vec3 n=b.shadingNormal;
    float co=dot(n,b.wo);
    vec3 view=normalize(alpha*b.wo+((1.-alpha)*co)*n);
    vec3 axis=cross(n,view);
    axis=dot(axis,axis)>1.e-12?normalize(axis):tangentFrame(n)[0];
    vec2 disk=sqrt(u.x)*vec2(cos(twoPi*u.y),sin(twoPi*u.y));
    float radius=sqrt(max(0.,1.-disk.x*disk.x));
    disk.y=mix(radius,disk.y,.5+.5*dot(view,n));
    vec3 m=axis*disk.x+cross(view,axis)*disk.y+view*sqrt(max(0.,1.-dot(disk,disk)));
    vec3 h=normalize(alpha*m+(1.-alpha)*max(0.,dot(m,n))*n);
    return reflect(-b.wo,h);
}
float bsdfPdf(SurfaceBsdf b,vec3 wi){
    float co=dot(b.shadingNormal,b.wo);
    if(dot(b.n,wi)<=0. || dot(b.shadingNormal,wi)<=0. || co<=0.)return 0.;
    float p=specularProbability(b);
    if(p==0.)return diffusePdf(b,wi);
    float spec=ggxPdf(b,wi);
    return p==1.?spec:mix(diffusePdf(b,wi),spec,p);
}
vec3 sampleBsdf(SurfaceBsdf b,vec2 u){
    float p=specularProbability(b);
    if(p==1.)return sampleGgx(b,u);
    if(u.x<p)return sampleGgx(b,vec2(u.x/p,u.y));
    return sampleDiffuse(b,vec2((u.x-p)/(1.-p),u.y));
}
