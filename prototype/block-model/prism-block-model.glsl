// Standalone descriptor; when appending to Terrain remove this declaration
// and make MODEL_WORD(i) read material[geometryBase + i].
layout(set=0,binding=11,std430) readonly buffer ModelGeometry { uint modelGeometry[]; };
#define MODEL_WORD(i) modelGeometry[i]

struct PrismModelHit { float t; vec3 normal; vec2 uv; vec3 linearColor; bool textured; };

bool prismHasBlockModel(uint id){
    return id<MODEL_WORD(0u) && MODEL_WORD(3u+2u*id)>0u;
}
vec3 prismModelVec3(uint at){
    return uintBitsToFloat(uvec3(MODEL_WORD(at),MODEL_WORD(at+1u),MODEL_WORD(at+2u)));
}
vec2 prismModelVec2(uint at){
    return uintBitsToFloat(uvec2(MODEL_WORD(at),MODEL_WORD(at+1u)));
}
uint prismModelTexel(uint tile, vec2 uv){
    uvec2 q=uvec2(clamp(floor(uv*16.),vec2(0),vec2(15)));
    return MODEL_WORD(MODEL_WORD(1u)+256u*tile+16u*q.y+q.x);
}
vec3 prismModelLinear(uint texel){
    vec3 s=vec3(texel&255u,(texel>>8u)&255u,(texel>>16u)&255u)/255.;
    return mix(s/12.92,pow((s+.055)/1.055,vec3(2.4)),greaterThan(s,vec3(.04045)));
}
bool prismIntersectBlockModel(uint id,vec3 localOrigin,vec3 d,float lo,float hi,out PrismModelHit hit){
    if(!prismHasBlockModel(id))return false;
    uint start=MODEL_WORD(2u+2u*id), count=MODEL_WORD(3u+2u*id);
    uint head=2u+2u*MODEL_WORD(0u)+17u*start;
    bool found=false;
    float nearest=hi;
    for(uint i=0u;i<count;++i){
        uint at=head+17u*i;
        vec3 a=prismModelVec3(at);
        vec3 e=prismModelVec3(at+3u)-a, f=prismModelVec3(at+6u)-a;
        vec3 q=cross(d,f);
        float det=dot(e,q);
        if(abs(det)<1e-8)continue;
        vec3 s=localOrigin-a;
        float j=dot(s,q)/det;
        vec3 r=cross(s,e);
        float k=dot(d,r)/det;
        if(min(j,min(k,1.-j-k)) < -1e-6)continue;
        float t=dot(f,r)/det;
        if(t<max(lo-1e-5,0.) || t>nearest+1e-5)continue;
        vec2 uv=prismModelVec2(at+9u)*(1.-j-k)+prismModelVec2(at+11u)*j+prismModelVec2(at+13u)*k;
        uint tile=MODEL_WORD(at+15u), flags=MODEL_WORD(at+16u);
        uint texel=tile!=0u?prismModelTexel(tile,uv):0u;
        if((flags&1u)!=0u&&(texel>>24u)<128u)continue;
        vec3 normal=normalize(cross(e,f));
        if(dot(normal,d)>0.)normal=-normal;
        hit=PrismModelHit(t,normal,uv,prismModelLinear(texel),tile!=0u);
        nearest=t;
        found=true;
    }
    return found;
}
