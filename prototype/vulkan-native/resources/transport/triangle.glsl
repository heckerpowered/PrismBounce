// The unit square first maps to the arc AC by swept spherical area, then
// along the great circle from B by cosine. The inverse is needed by MIS.
struct SphericalTriangle {vec3 a,b,c; float area;};
float solidAngle(vec3 a,vec3 b,vec3 c){
    float volume=abs(dot(a,cross(b-a,c-a)));
    if(volume<1.e-16)return 0.;
    return 2.*atan(volume,1.+dot(a,b)+dot(b,c)+dot(c,a));
}
SphericalTriangle sphericalTriangle(uint at,vec3 receiver){
    SphericalTriangle t;
    t.area=0.;
#ifdef PRISM_SOLID_ANGLE
    vec3 a=prismReadMeshVec3(at)-receiver;
    vec3 b=prismReadMeshVec3(at+3u)-receiver;
    vec3 c=prismReadMeshVec3(at+6u)-receiver;
    if(min(min(dot(a,a),dot(b,b)),dot(c,c))<1.e-10)return t;
    t.a=normalize(a); t.b=normalize(b); t.c=normalize(c);
    float area=solidAngle(t.a,t.b,t.c);
    if(area>.0005 && area<5.9 && min(dot(t.a,t.b),min(dot(t.a,t.c),dot(t.b,t.c)))>-.9998)
        t.area=area;
#endif
    return t;
}
float invertLinear(float u,float a,float b){
    return u*(a+b)/(a+sqrt(mix(a*a,b*b,u)));
}
vec4 cosineCorners(SphericalTriangle t,vec3 normal){
#ifdef PRISM_PRODUCT
    float b=dot(t.b,normal);
    return max(vec4(.02),vec4(b,b,dot(t.a,normal),dot(t.c,normal)));
#else
    return vec4(1);
#endif
}
vec2 warpProduct(vec2 u,vec4 weights){
    float v=invertLinear(u.y,weights.x+weights.y,weights.z+weights.w);
    vec2 row=mix(weights.xy,weights.zw,v);
    return vec2(invertLinear(u.x,row.x,row.y),v);
}
float productDensity(vec2 u,vec4 weights){
    vec2 row=mix(weights.xy,weights.zw,u.y);
    return 4.*mix(row.x,row.y,u.x)/dot(weights,vec4(1));
}
vec3 sphericalDirection(SphericalTriangle t,vec2 u){
    vec3 tangent=normalize(t.c-t.a*dot(t.a,t.c));
    float theta=.5*u.x*t.area;
    // Solve tan(area/2) for the half-angle on AC without subtracting two acosines.
    float x=(1.+dot(t.a,t.b))*sin(theta);
    float y=abs(dot(t.a,cross(t.b,tangent)))*cos(theta)-dot(t.b,tangent)*sin(theta);
    vec3 edge=normalize((y*y-x*x)*t.a+2.*x*y*tangent);
    float z=clamp(mix(1.,dot(t.b,edge),u.y),-1.,1.);
    return t.b*z+sqrt(max(0.,1.-z*z))*normalize(edge-dot(edge,t.b)*t.b);
}
// Zero denotes the uniform-area fallback. Otherwise return the density in
// solid angle before the ray is projected onto the emitter's plane.
bool geometrySample(uint at,vec3 p,vec3 normal,vec2 u,out vec2 bary,out float solidAnglePdf){
    SphericalTriangle t=sphericalTriangle(at,p);
    solidAnglePdf=0.;
    if(t.area==0.){
        float r=sqrt(u.x);
        bary=r*vec2(1.-u.y,u.y);
        return true;
    }
    vec2 warped=u;
    float density=1.;
#ifdef PRISM_PRODUCT
    // A phase event has no projected cosine. Its product map is uniform.
    if(dot(normal,normal)>0.){
        vec4 corners=cosineCorners(t,normal);
        warped=warpProduct(u,corners);
        density=productDensity(warped,corners);
    }
#endif
    vec3 d=sphericalDirection(t,warped);
    vec3 a=prismReadMeshVec3(at),e=prismReadMeshVec3(at+3u)-a,f=prismReadMeshVec3(at+6u)-a;
    vec3 q=cross(d,f),s=p-a;
    float det=dot(e,q);
    if(abs(det)<1.e-15)return false;
    bary=vec2(dot(q,s),dot(d,cross(s,e)))/det;
    if(any(lessThan(bary,vec2(-.0001))) || bary.x+bary.y>1.0001)return false;
    bary=max(bary,vec2(0));
    bary/=max(1.,bary.x+bary.y);
    solidAnglePdf=density/t.area;
    return true;
}

float areaFromSolidAngle(float pdf,vec3 n,vec3 delta){
    float r2=dot(delta,delta);
    if(r2<1.e-20)return 0.;
    return pdf*(abs(dot(n,delta))*inversesqrt(r2))/r2;
}

// A texture draw or an independently hit emitter needs the inverse map.
float geometryDensity(uint at,vec3 p,vec3 normal,vec3 point,float inverseArea){
    SphericalTriangle t=sphericalTriangle(at,p);
    if(t.area==0.)return inverseArea;
    vec3 d=point-p;
    if(dot(d,d)<1.e-20)return 0.;
    vec3 a=prismReadMeshVec3(at);
    vec3 n=normalize(cross(prismReadMeshVec3(at+3u)-a,prismReadMeshVec3(at+6u)-a));
    float density=1.;
#ifdef PRISM_PRODUCT
    if(dot(normal,normal)>0.){
        vec3 wi=normalize(d);
        vec3 crossing=cross(cross(t.b,wi),cross(t.a,t.c));
        vec2 u=vec2(0);
        if(dot(crossing,crossing)>=1.e-25){
            vec3 q=normalize(crossing);
            if(dot(q,t.a+t.c)<0.)q=-q;
            u=vec2(solidAngle(t.a,t.b,q)/t.area,(1.-dot(t.b,wi))/max(1.e-12,1.-dot(t.b,q)));
        }
        density=productDensity(clamp(u,vec2(0),vec2(1)),cosineCorners(t,normal));
    }
#endif
    return areaFromSolidAngle(density/t.area,n,d);
}
