// PBM1 positions are capture-relative. Section instances add a translation only.
vec3 trianglePoint(uint triangle,vec2 uv) {
    uint at=meshTriangle(triangle);
    vec3 a=prismReadMeshVec3(at);
    vec3 e=prismReadMeshVec3(at+3u)-a, f=prismReadMeshVec3(at+6u)-a;
    precise vec3 point=a+fma(e,vec3(uv.x),f*uv.y);
    return point;
}

vec3 offsetPlane(vec3 p,vec3 n,float extent) {
    // Bound interpolation and section translation error, project it onto the
    // geometric normal, then round away from the plane by at least one ULP.
    vec3 error=abs(p)*2.3841858e-7+vec3(3.576279e-7*extent+1.e-6);
    precise vec3 q=p+n*dot(error,abs(n));
    for(int axis=0;axis<3;axis++){
        if(n[axis]==0. || abs(q[axis])<1.e-30)continue;
        int stepBits=sign(q[axis])==sign(n[axis])?1:-1;
        q[axis]=intBitsToFloat(floatBitsToInt(q[axis])+stepBits);
    }
    return q;
}
vec3 surfaceOrigin(Hit h) {
    float extent=1.;
    if(h.triangle<PRISM_MESH_WORD(2u)){
        uint at=meshTriangle(h.triangle);
        vec3 a=prismReadMeshVec3(at);
        vec3 edges=max(abs(prismReadMeshVec3(at+3u)-a),abs(prismReadMeshVec3(at+6u)-a));
        extent=max(edges.x,max(edges.y,edges.z));
    }
    return offsetPlane(h.point,h.normal,extent);
}
bool shadowBlocked(vec3 source,vec3 destination,vec3 normal) {
    vec3 segment=offsetPlane(destination,normal,1.)-source;
    float lengthToEnd=length(segment);
    if(lengthToEnd<=1.e-6)return true;
    return traceOccluded(source,segment/lengthToEnd,0.,lengthToEnd,surfaceShadow);
}

float materialRoughness(uint id) {
#ifdef PRISM_EON
    return id==0xffffffffu?.65:uintBitsToFloat(material[surfaceTable(id)+2u]);
#else
    return 0.;
#endif
}
float scatterRadius(uint id){
    return id==0xffffffffu?0.:uintBitsToFloat(material[surfaceTable(id)+3u]);
}

struct RayCone { float diameter,spread; };
RayCone cameraCone() {
    return RayCone(0.,2.*camera.eyeFov.w/float(imageSize(outputImage).y));
}
void advanceCone(inout RayCone cone,float distanceAlongRay){
    cone.diameter+=cone.spread*distanceAlongRay;
}
void scatterCone(inout RayCone cone,float roughness){
    cone.spread=min(2.,cone.spread+.5+.5*roughness);
}

float footprintLevel(Hit h,vec3 direction,float diameter){
    if(h.triangle>=PRISM_MESH_WORD(2u))return 0.;
    uint at=meshTriangle(h.triangle);
    vec3 a=prismReadMeshVec3(at);
    vec3 edges=cross(prismReadMeshVec3(at+3u)-a,prismReadMeshVec3(at+6u)-a);
    vec2 uv=prismReadMeshVec2(at+9u);
    mat2 chart=mat2(prismReadMeshVec2(at+11u)-uv,prismReadMeshVec2(at+13u)-uv);
    uint entry=4u+8u*h.id;
    float texels=float(PRISM_MATERIAL_WORD(entry))*float(PRISM_MATERIAL_WORD(entry+1u));
    float density=texels*abs(determinant(chart))/max(length(edges),1.e-16);
    float projected=diameter/max(.001,abs(dot(direction,h.normal)));
    return clamp(log2(max(1.,projected*sqrt(density))),0.,float(material[surfaceTable(h.id)+1u]));
}
vec3 tintColor(uint id){
    uint word=PRISM_MATERIAL_WORD(4u+8u*id+4u);
    return prismDecodeSrgb(vec3((word>>16u)&255u,(word>>8u)&255u,word&255u)/255.);
}
vec3 mipColor(uint id,vec2 uv,uint level){
    uint entry=material[surfaceTable(id)]+3u*(level-1u);
    uvec2 size=uvec2(material[entry+1u],material[entry+2u]);
    uvec2 at=min(uvec2(clamp(uv,vec2(0),vec2(1))*vec2(size)),size-1u);
    uint word=material[material[entry]+at.x+at.y*size.x];
    return vec3(word&1023u,(word>>10u)&1023u,word>>20u)*(1./1023.)*tintColor(id);
}
vec3 surfaceColor(Hit h,vec3 direction,RayCone cone){
    vec3 rgb=h.surface.albedo;
#ifdef PRISM_RAY_CONE
    float level=footprintLevel(h,direction,cone.diameter);
    if(level>0.){
        uint upper=uint(ceil(level));
        vec3 low=upper==1u?rgb:mipColor(h.id,h.uv,upper-1u);
        rgb=mix(low,mipColor(h.id,h.uv,upper),level-float(upper-1u));
    }
#endif
    return rgb*.86;
}
