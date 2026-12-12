// NEE-AT feedback occupies the end of binding 12. Only the feedback pass
// reads last frame's pixel picks. All later passes see immutable samplers.
const uint FEEDBACK_ROOT=DUPLICATE_START+2u*DUPLICATION_SLOTS;
const uint LOCAL_LIGHTS=FEEDBACK_ROOT+FEEDBACK_NODES;
uint feedbackTileCount(){
    ivec2 size=(imageSize(outputImage)+7)/8;
    return uint(size.x*size.y);
}
uint tileLights(ivec2 tile){
    return LOCAL_LIGHTS+8u*uint(tile.y*((imageSize(outputImage).x+7)/8)+tile.x);
}
uint pixelLight(ivec2 p){return LOCAL_LIGHTS+8u*feedbackTileCount()+2u*frameAddress(p);}
uint nodeFeedback(uint node){
    return FEEDBACK_ROOT+(node-material[lightTable()])/12u;
}
void recordLight(ivec2 pixel,uint triangle,float weight){
    uint at=pixelLight(pixel);
    spatial[at]=weight>0.?triangle+1u:0u;
    spatial[at+1u]=floatBitsToUint(weight);
}

struct LightGuide {uvec4 triangles;vec4 weights;float localShare,globalShare;};
LightGuide lookupLights(vec3 p,vec3 n){
    LightGuide g=LightGuide(uvec4(0),vec4(0),0.,0.);
#if !defined(PASS_VISIBILITY) && !defined(PASS_PREPARE) && !defined(PASS_FEEDBACK)
    if(!haveHistory() || spatial[FEEDBACK_ROOT]==0u)return g;
    g.globalShare=.2;
    if(dot(n,n)<.5)return g;
    vec3 d=p-camera.eyeFov.xyz;
    float z=dot(d,camera.forwardAspect.xyz);
    if(z<=0.)return g;
    vec2 ndc=vec2(dot(d,camera.right.xyz)/camera.forwardAspect.w,dot(d,camera.up.xyz))/(z*camera.eyeFov.w);
    if(any(greaterThanEqual(abs(ndc),vec2(1))))return g;
    ivec2 size=imageSize(outputImage);
    ivec2 pixel=min(ivec2((.5+.5*ndc)*vec2(size)),size-1);
    uint at=tileLights(pixel/8);
    for(uint i=0u;i<4u;i++){
        g.triangles[i]=spatial[at+2u*i];
        g.weights[i]=uintBitsToFloat(spatial[at+2u*i+1u]);
    }
    float mass=dot(g.weights,vec4(1));
    if(mass>0.){
        g.weights/=mass;
        g.localShare=.35;
    }
#endif
    return g;
}
uint sampleLocal(LightGuide guide,inout float u){
    float x=u/guide.localShare;
    uint selected=0u;
    for(uint i=0u;i<4u;i++){
        if(guide.weights[i]<=0.)continue;
        selected=i;
        if(x<guide.weights[i])break;
        x-=guide.weights[i];
    }
    u=clamp(x/guide.weights[selected],0.,.99999994);
    return lightLeaf(guide.triangles[selected]-1u);
}
float feedbackSplit(uint parent){
    uint left=material[parent+8u];
    return float(spatial[nodeFeedback(left)])/float(spatial[nodeFeedback(parent)]);
}
float guidedProbability(LightGuide guide,uint leaf,float ordinary){
    if(guide.globalShare<=0.)return ordinary;
    float local=0.;
    uint key=material[leaf+10u]+1u;
    for(int i=0;i<4;i++)if(guide.triangles[i]==key)local+=guide.weights[i];
    float global=float(spatial[nodeFeedback(leaf)])/float(spatial[FEEDBACK_ROOT]);
    return (1.-guide.globalShare-guide.localShare)*ordinary+guide.globalShare*global+guide.localShare*local;
}
