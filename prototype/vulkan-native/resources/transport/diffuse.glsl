// Portsmouth, Kutz & Hill (JCGT 2025), energy compensation and fitted CLTC.
#ifdef PASS_WAVE_LAMBERT
// This pipeline only receives non-emitting, zero-roughness diffuse materials.
#undef PRISM_EON
#undef PRISM_CLTC
#endif
const float invPi=.3183098861837907;
const float twoPi=6.283185307179586;

float directionalLoss(float mu,float r){
    float t=1.-clamp(mu,0.,1.);
    float directional=t*(.0571085289+t*(.491881867+t*(-.332181442+.0714429953*t)));
    return max(0.,r*(.287793409-directional)/(1.+.287793409*r));
}

// Returns f * |n.wi|. Both wo and wi point away from the surface.
vec4 diffuseResponse(SurfaceBsdf b,vec3 wi,vec4 rho){
    float ci=max(0.,dot(wi,b.shadingNormal)),co=max(0.,dot(b.wo,b.shadingNormal));
    vec4 lambert=rho*(invPi*ci);
#ifdef PRISM_EON
    float r=b.roughness;
    if(ci<=0. || r==0.)return lambert;
    float s=dot(wi,b.wo)-ci*co;
    float scale=1./(1.+.287793409*r);
    float single=scale*(1.+r*(s>0.?s/max(ci,co):s));
    float avg=scale*(1.+r*(2./3.-28.*invPi/15.));
    vec4 bounce=rho*avg/(1.-rho*(1.-avg));
    return lambert*(single+bounce*directionalLoss(ci,r)*directionalLoss(co,r)/max(1.-avg,1.e-7));
#else
    return lambert;
#endif
}

#ifdef PRISM_CLTC
struct Lobe { mat3 frame,warp; float diskScale,uniformPart; };
Lobe fittedLobe(SurfaceBsdf b){
    float r=b.roughness,mu=clamp(dot(b.shadingNormal,b.wo),0.,1.);
    vec3 t=b.wo-b.shadingNormal*mu;
    t=dot(t,t)>1.e-9?normalize(t):tangentFrame(b.shadingNormal)[0];
    float a=1.+r*(.303392+mu*(-.518982+.111709*mu)+r*(-.276266+.335918*mu));
    float shift=r*(-1.16407+1.15859*mu+r*(.150815-.150105*mu))/(mu*mu*mu-1.43545);
    float c=1.+r*(.20013+mu*(-.506373+.261777*mu));
    float d=r*(.540852+mu*(-1.01625+.475392*mu))/(mu*(mu+.0725628)-1.0743);
    float defensive=pow(r,.1)*(.162925+mu*(-.372058+mu*(.538233-.290822*mu)));
    return Lobe(mat3(t,cross(b.shadingNormal,t),b.shadingNormal),mat3(a,0,d, 0,c,0, shift,0,1),inversesqrt(1.+d*d),defensive);
}

float lobeDensity(Lobe l,vec3 wi){
    vec3 local=transpose(l.frame)*wi;
    if(local.z<=0.)return 0.;
    vec3 pre=inverse(l.warp)*local;
    float len2=dot(pre,pre);
    float jacobian=1./(abs(determinant(l.warp))*len2*len2);
    float clipped=2.*invPi*max(pre.z,0.)*jacobian/(1.+l.diskScale);
    return mix(clipped,.5*invPi,l.uniformPart);
}
#endif

float diffusePdf(SurfaceBsdf b,vec3 wi){
#ifdef PRISM_CLTC
    if(b.roughness>0.)return lobeDensity(fittedLobe(b),wi);
#endif
    return max(dot(wi,b.shadingNormal),0.)*invPi;
}
vec3 sampleDiffuse(SurfaceBsdf b,vec2 u){
#ifdef PRISM_CLTC
    if(b.roughness>0.){
        Lobe l=fittedLobe(b);
        float phi=twoPi*u.y;
        vec2 disk=vec2(cos(phi),sin(phi));
        if(u.x<l.uniformPart){
            float z=u.x/l.uniformPart;
            return l.frame*vec3(disk*sqrt(max(0.,1.-z*z)),z);
        }
        disk*=sqrt((u.x-l.uniformPart)/(1.-l.uniformPart));
        // At a fixed y, the preimage is [-sqrt(1-y²), k*sqrt(1-y²)].
        // Its length ratio to the full disk is independent of y.
        float k=l.diskScale;
        disk.x=.5*((1.+k)*disk.x+sign(l.warp[0].z)*(1.-k)*sqrt(max(0.,1.-disk.y*disk.y)));
        vec3 v=vec3(disk,sqrt(max(0.,1.-dot(disk,disk))));
        return normalize(l.frame*(l.warp*v));
    }
#endif
    return cosineRay(b.shadingNormal,u);
}
