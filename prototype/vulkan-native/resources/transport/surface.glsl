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
    if(lengthToEnd<=pathRayMin)return true;
#ifdef PRISM_VOLUME_WALK
    return traceOccluded(source,segment/lengthToEnd,pathRayMin,lengthToEnd,surfaceShadow);
#else
    return traceOccluded(source,segment/lengthToEnd,0.,lengthToEnd,surfaceShadow);
#endif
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

float texelDensity(uint triangle,uint id){
    uint at=meshTriangle(triangle);
    vec3 a=prismReadMeshVec3(at);
    vec3 edges=cross(prismReadMeshVec3(at+3u)-a,prismReadMeshVec3(at+6u)-a);
    vec2 uv=prismReadMeshVec2(at+9u);
    mat2 chart=mat2(prismReadMeshVec2(at+11u)-uv,prismReadMeshVec2(at+13u)-uv);
    uint entry=4u+8u*id;
    float texels=float(PRISM_MATERIAL_WORD(entry))*float(PRISM_MATERIAL_WORD(entry+1u));
    return sqrt(texels*abs(determinant(chart))/max(length(edges),1.e-16));
}

float footprintLevel(Hit h,vec3 direction,float diameter){
    if(h.triangle>=PRISM_MESH_WORD(2u))return 0.;
    float projected=diameter/max(.001,abs(dot(direction,h.normal)));
    return clamp(log2(max(1.,projected*texelDensity(h.triangle,h.id))),0.,float(material[surfaceTable(h.id)+1u]));
}
MaterialLevel mipLevel(uint id,uint level){
    uint entry=material[surfaceTable(id)]+3u*(level-1u);
    ivec2 size=ivec2(material[entry+1u],material[entry+2u]);
    bool cutout=PRISM_MATERIAL_WORD(4u+8u*id+3u)==1u;
    return MaterialLevel(material[entry],size,false,cutout);
}
vec4 mipColor(uint id,vec2 uv,uint level){
    vec4 value=sampleLevel(id,mipLevel(id,level),uv);
    return vec4(value.rgb*tintColor(id),value.a);
}
vec3 surfaceColor(Hit h,vec3 direction,RayCone cone){
    vec3 rgb=h.surface.albedo;
#ifdef PRISM_RAY_CONE
    float level=footprintLevel(h,direction,cone.diameter);
    if(level>0.){
        uint upper=uint(ceil(level));
#ifdef PRISM_BILINEAR
        vec4 base=vec4(rgb*h.surface.alpha,h.surface.alpha);
#else
        vec4 base=vec4(rgb,1.);
#endif
        vec4 low=upper==1u?base:mipColor(h.id,h.uv,upper-1u);
        rgb=unassociatedColor(mix(low,mipColor(h.id,h.uv,upper),level-float(upper-1u)));
    }
#endif
    return rgb*.86;
}

float coverageMip(uint id,vec2 uv,uint level){
    MaterialLevel grid=mipLevel(id,level);
    ivec2 pos=min(ivec2(clamp(uv,vec2(0),vec2(1))*vec2(grid.size)),grid.size-1);
    return mipCoverage(grid.data,grid.size,uint(pos.x+grid.size.x*pos.y));
}

float cellThreshold(vec3 p,uint id,int level){
    uvec3 cell=uvec3(ivec3(floor(p*exp2(float(level)))));
    uint bits=hash(id^hash(cell.x)^hash(cell.y*65537u)^hash(cell.z*1000003u)^hash(uint(level)));
    return (float(bits>>9)+.5)/8388608.;
}

// Use the same capture-space pattern for a visible surface, an emitter and
// any shadow query. Blend adjacent scales and invert the resulting triangular
// or trapezoidal distribution so the threshold remains uniform.
bool coveredCutout(uint id,uint triangle,vec2 bary,vec2 uv,float alpha,vec4 eyeFov){
    vec3 point=trianglePoint(triangle,bary);
    float footprint=max(1.e-6,distance(point,eyeFov.xyz)*(2.*eyeFov.w/float(imageSize(outputImage).y)));
#ifdef PRISM_COVERAGE_MIPS
    float level=clamp(log2(max(1.,footprint*texelDensity(triangle,id))),0.,float(material[surfaceTable(id)+1u]));
    if(level>0.){
        uint upper=uint(ceil(level));
        float lower=upper==1u?alpha:coverageMip(id,uv,upper-1u);
        alpha=mix(lower,coverageMip(id,uv,upper),level-float(upper-1u));
    }
#endif
    if(alpha<=0. || alpha>=1.)return alpha>=1.;
    float density=clamp(log2(2./footprint),-10.,13.);
    int coarse=int(floor(density));
    float f=fract(density);
    float x=mix(cellThreshold(point,id,coarse),cellThreshold(point,id,coarse+1),f);
    float a=min(f,1.-f),b=1.-a;
    if(a>1.e-5){
        if(x<a)x=.5*x*x/(a*b);
        else if(x>b)x=1.-.5*(1.-x)*(1.-x)/(a*b);
        else x=(x-.5*a)/b;
    }
    return alpha>x;
}
