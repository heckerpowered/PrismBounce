// 16-byte records, two banks. Slot 0 describes the receiver. Endpoints and
// their interface pairs, volume, path, suffix, lens, SSS and GI do not alias.
layout(std430,set=0,binding=12) buffer SpatialStorage { uint spatial[]; };
layout(std430,set=0,binding=13) buffer VisibilityStorage { uvec4 pixels[]; };
const int DI_SLOT=1, FOG_SLOT=3, PT_SLOT=4, SUFFIX_SLOT=6, AREA_SLOT=7;
const int SSS_SLOT=8, GI_SLOT=9, GRADIENT_SLOT=12;
const uint WORLD_START=HEADER_WORDS;
const uint GRID_START=WORLD_START+2u*WORLD_CELLS*WORLD_WORDS;
const uint DUPLICATE_START=GRID_START+4u*GRID_SAMPLES;
int tileWidth(){return camera.restirMode-4;}
int writeBank(){return camera.historyState&1;}
bool haveHistory(){return camera.historyState>=2;}
ivec2 tileCount(){return (imageSize(outputImage)+tileWidth()-1)/tileWidth();}
int historyBase(int bank){
    ivec2 size=tileCount();
    return bank*(4+HISTORY_STRIDE*size.x*size.y);
}
int tileRecord(ivec2 tile,int bank){
    return historyBase(bank)+4+HISTORY_STRIDE*(tile.y*tileCount().x+tile.x);
}
int destination(ivec2 p){return tileRecord(p/tileWidth(),writeBank());}
bool tileLeader(ivec2 p){return all(equal(p%tileWidth(),ivec2(0)));}
uint frameAddress(ivec2 p){
    return uint(p.x+p.y*imageSize(outputImage).x);
}
uint pixelPlane(int plane,ivec2 p){
    ivec2 size=imageSize(outputImage);
    return uint(plane)*uint(size.x*size.y)+frameAddress(p);
}

uint encodeNormal(vec3 n){
    n/=max(1.e-10,dot(abs(n),vec3(1)));
    vec2 oct=n.z>=0.?n.xy:(1.-abs(n.yx))*mix(vec2(-1),vec2(1),greaterThanEqual(n.xy,vec2(0)));
    return packSnorm2x16(oct);
}
vec3 decodeNormal(uint bits){
    vec2 v=unpackSnorm2x16(bits);
    vec3 n=vec3(v,1.-abs(v.x)-abs(v.y));
    n.xy-=clamp(-n.z,0.,1.)*mix(vec2(-1),vec2(1),greaterThanEqual(v,vec2(0)));
    return normalize(n);
}

uvec4 loadSpatial(uint at){
    return uvec4(spatial[at],spatial[at+1u],spatial[at+2u],spatial[at+3u]);
}
void storeSpatial(uint at,uvec4 record){
    spatial[at]=record.x;spatial[at+1u]=record.y;spatial[at+2u]=record.z;spatial[at+3u]=record.w;
}
uint worldKey(vec3 p,vec3 n){
    // Fixed half-block cells survive camera motion and view frustum changes.
    uvec3 c=uvec3(ivec3(floor(p*2.)));
    uint side=uint(dot(n,vec3(1,3,5))+6.);
    return hash(hash(c.x)^hash(c.y*101u)^hash(c.z*99991u)^hash(side))|1u;
}
uint worldAddress(uint key,int bank){
    uint slot=hash(key^0xd188ef75u)%WORLD_CELLS;
    return WORLD_START+(uint(bank)*WORLD_CELLS+slot)*WORLD_WORDS;
}
uint previousCell(vec3 p,vec3 n){
    if(!haveHistory() || dot(n,n)<.5)return 0u;
    uint key=worldKey(p,n),at=worldAddress(key,1-writeBank());
    if(spatial[at+1u]!=key || camera.seed-spatial[at+2u]>32u)return 0u;
    return dot(decodeNormal(spatial[at+3u]),n)>.95?at:0u;
}
void carryWorld(uint slot){
    uint stride=WORLD_WORDS*WORLD_CELLS,offset=WORLD_START+WORLD_WORDS*slot;
    uint src=offset+uint(1-writeBank())*stride,dst=offset+uint(writeBank())*stride;
    spatial[dst]=0u;
    bool valid=haveHistory() && camera.seed-spatial[src+2u]<=32u;
    for(uint i=1u;i<WORLD_WORDS;i++)spatial[dst+i]=valid?spatial[src+i]:0u;
}

uint duplicateAddress(uint lineage,int bank){
    return DUPLICATE_START+uint(bank)*DUPLICATION_SLOTS+hash(lineage)%DUPLICATION_SLOTS;
}

uint feedbackTriangle(vec3 p,vec3 n){
#ifdef PRISM_NEE_AT
    uint at=previousCell(p,n);
    if(at!=0u && spatial[at+7u]!=0u && spatial[at+18u]!=0u)return spatial[at+4u];
#endif
    return 0xffffffffu;
}

float guideMix(vec3 p,vec3 n,out vec3 axis){
    axis=n;
#ifdef PRISM_PG
    uint at=previousCell(p,n);
    if(at!=0u && spatial[at+17u]!=0u){
        axis=decodeNormal(spatial[at+16u]);
        if(dot(axis,n)>0.)return .3;
    }
#endif
    return 0.;
}
float continuationPdf(vec3 p,Diffuse b,vec3 wi){
    vec3 axis;
    float weight=guideMix(p,b.n,axis);
    return mix(diffusePdf(b,wi),9./twoPi*pow(max(dot(axis,wi),0.),8.),weight);
}
vec3 continuationSample(vec3 p,Diffuse b,vec2 u){
    vec3 axis;
    float weight=guideMix(p,b.n,axis);
    if(u.x>=weight)return sampleDiffuse(b,vec2((u.x-weight)/(1.-weight),u.y));
    float z=pow(u.x/weight,1./9.);
    return axis*z+tangentFrame(axis)*vec2(cos(twoPi*u.y),sin(twoPi*u.y))*sqrt(max(0.,1.-z*z));
}
