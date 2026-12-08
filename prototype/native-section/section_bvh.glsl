// Consume the little-endian PBM1 words from section_mesh.py.
#ifndef PRISM_MESH_WORD
#error PRISM_MESH_WORD must index the PBM1 storage buffer
#endif
// Alpha, transparency and texture policy belong to the captured material loader.
bool prismAcceptSurface(uint materialId, vec2 uv);
struct PrismMeshHit { float t; vec3 normal; vec2 uv; uint materialId; uint triangleId; vec3 geometricNormal; };

vec3 prismReadMeshVec3(uint i) {
    return uintBitsToFloat(uvec3(PRISM_MESH_WORD(i),PRISM_MESH_WORD(i+1u),PRISM_MESH_WORD(i+2u)));
}
vec2 prismReadMeshVec2(uint i) {
    return uintBitsToFloat(uvec2(PRISM_MESH_WORD(i),PRISM_MESH_WORD(i+1u)));
}
bool prismMeshBounds(vec3 o, vec3 d, vec3 low, vec3 high, float minT, float maxT, out float enter) {
    for (int i=0;i<3;i++) {
        if (abs(d[i])<1e-12) {
            if (o[i]<low[i] || o[i]>high[i]) return false;
        } else {
            float a=(low[i]-o[i])/d[i], b=(high[i]-o[i])/d[i];
            minT=max(minT,min(a,b));
            maxT=min(maxT,max(a,b));
            if (minT>maxT) return false;
        }
    }
    enter=minT;
    return true;
}
bool prismMeshNodeBounds(uint node,vec3 o,vec3 d,float minT,float maxT,out float enter) {
    uint i=4u+10u*node;
    return prismMeshBounds(o,d,prismReadMeshVec3(i),prismReadMeshVec3(i+3u),minT,maxT,enter);
}
bool prismMeshTriangle(uint t,vec3 o,vec3 d,float minT,float maxT,out PrismMeshHit hit) {
    uint at=4u+10u*PRISM_MESH_WORD(1u)+16u*t;
    vec3 a=prismReadMeshVec3(at), e=prismReadMeshVec3(at+3u)-a, f=prismReadMeshVec3(at+6u)-a;
    vec3 q=cross(d,f);
    float det=dot(e,q);
    if(abs(det)<1e-8)return false;
    vec3 s=o-a, r=cross(s,e);
    float u=dot(s,q)/det, v=dot(d,r)/det, distance=dot(f,r)/det;
    if(min(u,min(v,1.-u-v)) < -1e-6 || distance<minT || distance>=maxT)return false;
    vec2 uv=prismReadMeshVec2(at+9u)*(1.-u-v)+prismReadMeshVec2(at+11u)*u+prismReadMeshVec2(at+13u)*v;
    uint materialId=PRISM_MESH_WORD(at+15u);
    if(!prismAcceptSurface(materialId,uv))return false;
    vec3 n=normalize(cross(e,f));
    hit=PrismMeshHit(distance,dot(d,n)>0.?-n:n,uv,materialId,t,n);
    return true;
}
// The CPU builds balanced binary trees from a uint primitive count; depth < 32.
bool prismMeshTrace(vec3 o,vec3 d,float minT,float maxT,out PrismMeshHit hit) {
    uint count=PRISM_MESH_WORD(1u);
    if(count==0u)return false;
    uint stack[32];
    int height=1;
    stack[0]=0u;
    bool found=false;
    while(height>0){
        uint node=stack[--height];
        float firstHit;
        if(!prismMeshNodeBounds(node,o,d,minT,maxT,firstHit))continue;
        uint i=4u+10u*node;
        uint n=PRISM_MESH_WORD(i+9u);
        if(n>0u){
            uint first=PRISM_MESH_WORD(i+8u);
            for(uint primitive=first;primitive<first+n;primitive++){
                PrismMeshHit selected;
                if(prismMeshTriangle(primitive,o,d,minT,maxT,selected)){
                    hit=selected;maxT=hit.t;found=true;
                }
            }
        }else{
            uint left=PRISM_MESH_WORD(i+6u), right=PRISM_MESH_WORD(i+7u);
            float leftT,rightT;
            bool a=prismMeshNodeBounds(left,o,d,minT,maxT,leftT);
            bool b=prismMeshNodeBounds(right,o,d,minT,maxT,rightT);
            if(a&&b){
                stack[height++]=leftT<rightT?right:left;
                stack[height++]=leftT<rightT?left:right;
            }else if(a||b)stack[height++]=a?left:right;
        }
    }
    return found;
}
