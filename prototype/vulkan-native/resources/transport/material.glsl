// Keep the face-forward geometric normal n for visibility, offsets, Jacobians
// and emitter proposals. Only the scattering lobes use the shading normal.
struct SurfaceBsdf {
    vec3 n,wo,rho;
    float roughness;
    vec3 shadingNormal,f0;
    float metallic;
};

SurfaceBsdf diffuseOnly(vec3 n,vec3 wo,vec3 rho,float roughness){
    return SurfaceBsdf(n,wo,rho,roughness,n,vec3(0),0.);
}

// Two packed words per texel, in the same footprint as the MTL1 colour.
// Filter both columns with cutout coverage before unassociating the result.
mat2x4 pbrTexel(uint base,ivec2 size,ivec2 coord){
    ivec2 p=clamp(coord,ivec2(0),size-1);
    uint at=base+2u*uint(p.y*size.x+p.x);
    vec4 shape=unpackUnorm4x8(material[at]);
    vec4 spec=unpackUnorm4x8(material[at+1u]);
    return mat2x4(shape*spec.a,vec4(spec.rgb*spec.a,spec.a));
}
mat2x4 pbrLevel(uint id,vec2 uv,uint level){
    uint entry=4u+8u*id;
    ivec2 size=level==0u?ivec2(PRISM_MATERIAL_WORD(entry),PRISM_MATERIAL_WORD(entry+1u)):mipLevel(id,level).size;
    uint base=material[material[surfaceTable(id)+5u]+level];
    vec2 pos=clamp(uv,vec2(0),vec2(1))*vec2(size);
#ifdef PRISM_BILINEAR
    pos-=.5;
    ivec2 p=ivec2(floor(pos));
    vec2 f=fract(pos);
    mat2x4 top=(1.-f.x)*pbrTexel(base,size,p)+f.x*pbrTexel(base,size,p+ivec2(1,0));
    mat2x4 bottom=(1.-f.x)*pbrTexel(base,size,p+ivec2(0,1))+f.x*pbrTexel(base,size,p+1);
    return (1.-f.y)*top+f.y*bottom;
#else
    return pbrTexel(base,size,ivec2(pos));
#endif
}

// Recover increasing U and V from the actual PBM1 chart. Mirrored UVs
// change handedness independently of the front/back face of a quad.
vec3 mappedNormal(Hit h,vec3 wo,vec2 xy){
    if(dot(xy,xy)<1.e-10)return h.normal;
    uint at=meshTriangle(h.triangle);
    vec2 uv=prismReadMeshVec2(at+9u);
    vec2 du=prismReadMeshVec2(at+11u)-uv,dv=prismReadMeshVec2(at+13u)-uv;
    float det=du.x*dv.y-du.y*dv.x;
    if(abs(det)<1.e-12)return h.normal;
    vec3 a=prismReadMeshVec3(at);
    vec3 e=prismReadMeshVec3(at+3u)-a,f=prismReadMeshVec3(at+6u)-a;
    vec3 t=sign(det)*(e*dv.y-f*du.y);
    if(dot(t,t)<1.e-20)return h.normal;
    t=normalize(t);
    vec3 b=cross(h.normal,t);
    b*=sign(dot(b,sign(det)*(f*du.x-e*dv.x)));
    vec3 ns=normalize(t*xy.x+b*xy.y+h.normal*sqrt(max(1.e-6,1.-dot(xy,xy))));
    return dot(ns,wo)>1.e-5?ns:h.normal;
}

SurfaceBsdf surfaceBsdf(Hit h,vec3 direction,RayCone cone){
    float level=0.;
#ifdef PRISM_RAY_CONE
    level=footprintLevel(h,direction,cone.diameter);
#endif
    vec3 color=surfaceColor(h,level);
    SurfaceBsdf fallback=diffuseOnly(h.normal,-direction,color*.86,materialRoughness(h.id));
#if defined(PASS_WAVE_LAMBERT) || defined(PASS_WAVE_ROUGH)
    return fallback;
#else
    if(!hasPbr(h.id))return fallback;
    uint lower=uint(floor(level));
    mat2x4 data=pbrLevel(h.id,h.uv,lower);
    float t=fract(level);
    if(t>0.)data=(1.-t)*data+t*pbrLevel(h.id,h.uv,lower+1u);
    if(data[1].a<=0.)return fallback;
    vec4 shape=data[0]/data[1].a;
    vec3 f0=clamp(data[1].rgb/data[1].a,vec3(0),vec3(1));
    vec3 n=mappedNormal(h,-direction,(shape.xy*255.-128.)/127.);
    uint entry=surfaceTable(h.id);
    float r=material[entry+6u]!=0u?uintBitsToFloat(material[entry+2u]):shape.z;
    float metal=clamp(shape.w,0.,1.);
    return SurfaceBsdf(h.normal,-direction,color*(1.-metal),r,n,f0,metal);
#endif
}
