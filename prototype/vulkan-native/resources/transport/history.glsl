// 16-byte records, two banks. Slot 0 describes the receiver. Endpoints and
// their interface pairs, volume, path, suffix, lens, SSS and GI do not alias.
layout(std430,set=0,binding=12) buffer SpatialStorage { uint spatial[]; };
layout(std430,set=0,binding=13) buffer VisibilityStorage { uvec4 pixels[]; };
// ReservoirLayout emits only the offsets for enabled history slots.
#ifdef PRISM_VOLUME
const int FOG_ENV_SLOT=FOG_SLOT+1;
#endif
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
vec4 previousCoverageEye(){
    return uintBitsToFloat(historyRecords[historyBase(1-writeBank())]);
}
int tileRecord(ivec2 tile,int bank){
    return historyBase(bank)+4+HISTORY_STRIDE*(tile.y*tileCount().x+tile.x);
}
int destination(ivec2 p){return tileRecord(p/tileWidth(),writeBank());}
bool tileLeader(ivec2 p){return all(equal(p%tileWidth(),ivec2(0)));}
uint frameAddress(ivec2 p){
    return uint(p.x+p.y*imageSize(outputImage).x);
}
// Bin centers exclude the upper boundary, including after a torus shift.
vec2 unitSquare16(uint bits){
    return (vec2(bits&65535u,bits>>16u)+.5)/65536.;
}
uint primaryStream(ivec2 pixel){
    uint index=(camera.seed-1u)*(camera.samplesAndWitness&255u);
    return hash(hash(frameAddress(pixel)+1u)^hash(index));
}
uint pixelPlane(int plane,ivec2 p){
    ivec2 size=imageSize(outputImage);
    return uint(plane)*uint(size.x*size.y)+frameAddress(p);
}

bool projectHistory(vec3 target,bool direction,out ivec2 previous,out float z){
    if(!haveHistory())return false;
    int base=historyBase(1-writeBank());
    vec4 eye=uintBitsToFloat(historyRecords[base]);
    vec4 forward=uintBitsToFloat(historyRecords[base+1]);
    vec3 delta=direction?target:target-eye.xyz;
    z=dot(delta,forward.xyz);
    if(z<=0.)return false;
    vec2 proj=vec2(dot(delta,uintBitsToFloat(historyRecords[base+2].xyz))/forward.w,
                   dot(delta,uintBitsToFloat(historyRecords[base+3].xyz)));
    vec2 uv=.5+.5*proj/(z*eye.w);
    if(any(lessThan(uv,vec2(0))) || any(greaterThanEqual(uv,vec2(1))))return false;
    previous=min(ivec2(uv*vec2(imageSize(outputImage))),imageSize(outputImage)-1);
    return true;
}

// Pairing is an involution, so each tile has exactly one reciprocal spatial partner.
ivec2 pairedTile(ivec2 tile){
    uint bits=hash(camera.seed^0xa273831du);
    int axis=int(bits&1u),shift=int((bits>>1u)&1u);
    tile[axis]=((tile[axis]+shift)^1)-shift;
    return tile;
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

uint birthTile(ivec2 pixel){
    ivec2 tile=pixel/tileWidth();
    return uint(tile.y*tileCount().x+tile.x);
}
#ifdef PRISM_JOINT_PT
const uint ORIGINS=DUPLICATION_SLOTS/2u;
#else
const uint ORIGINS=DUPLICATION_SLOTS;
#endif
uint screenTiles(){
    ivec2 count=tileCount();
    return uint(count.x*count.y);
}
uint lineage(uint origin,bool direct){
    return direct?origin+ORIGINS:origin;
}
uint copiesOfPath(uint origin,bool direct,uint age){
    uint at=DUPLICATE_START+uint(1-writeBank())*DUPLICATION_SLOTS+lineage(origin,direct);
    return max(1u,(spatial[at]>>(4u*age))&15u);
}
void countPath(uint origin,bool direct,uint age){
    uint at=DUPLICATE_START+uint(writeBank())*DUPLICATION_SLOTS+lineage(origin,direct);
    uint shift=4u*age;
    uint old=atomicAdd(spatial[at],0u);
    // Each successful change increments one of eight saturating counters.
    // At most 120 increments can occur before the word is full.
    for(int i=0;i<=120;i++){
        if(((old>>shift)&15u)==15u)return;
        uint before=atomicCompSwap(spatial[at],old,old+(1u<<shift));
        if(before==old)return;
        old=before;
    }
}

// Fit up to three lobes per receiver cell to directions accepted by ReSTIR.
// Each component stores an octahedral axis and its decayed count and mean
// resultant length. Only the owning writer updates it, in the new bank.
#ifdef PRISM_PG
struct PathGuide {
    mat3 axes;
    vec3 mass,resultant;
};
PathGuide readGuide(uint at,vec3 n){
    PathGuide g=PathGuide(mat3(n,n,n),vec3(0),vec3(0));
    if(at==0u)return g;
    for(uint k=0u;k<3u;k++){
        vec2 info=unpackHalf2x16(spatial[at+17u+2u*k]);
        if(info.x<.01)continue;
        vec3 axis=decodeNormal(spatial[at+16u+2u*k]);
        if(dot(axis,n)<=0.)continue;
        g.axes[k]=axis;
        g.mass[k]=info.x;
        g.resultant[k]=clamp(info.y,0.,1.);
    }
    return g;
}
void fitGuide(uint at,uint old,vec3 n,vec3 wi,float energy){
    PathGuide g=readGuide(old,n);
    if(old!=0u)g.mass*=exp2(-.125*float(camera.seed-spatial[old+2u]));
    if(energy>0. && !isinf(energy) && dot(n,wi)>0.){
        int closest=-1,weakest=0;
        float best=.65;
        for(int k=0;k<3;k++){
            if(g.mass[k]<g.mass[weakest])weakest=k;
            float alignment=dot(g.axes[k],wi);
            if(g.mass[k]>.01 && alignment>best){closest=k;best=alignment;}
        }
        float w=energy/(energy+.05);
        if(closest>=0){
            vec3 sum=g.axes[closest]*(g.mass[closest]*g.resultant[closest])+wi*w;
            g.mass[closest]+=w;
            g.resultant[closest]=min(1.,length(sum)/g.mass[closest]);
            g.axes[closest]=normalize(sum);
        }else if(g.mass[weakest]<1.5*w){
            g.mass[weakest]=w;
            g.resultant[weakest]=1.;
            g.axes[weakest]=wi;
        }
    }
    for(uint k=0u;k<3u;k++){
        spatial[at+16u+2u*k]=encodeNormal(g.axes[k]);
        spatial[at+17u+2u*k]=packHalf2x16(vec2(g.mass[k],g.resultant[k]));
    }
}
// A normalized power-cosine lobe has mean cosine (a+1)/(a+2).
// Broad priors keep a single accepted sample from creating a needle lobe.
float guideExponent(float mass,float resultant){
    float mean=(mass*resultant+1.5)/(mass+2.);
    return clamp(1./max(1.e-4,1.-mean)-2.,1.,64.);
}
float guideShare(float total){return .5*total/(total+1.5);}
#endif

float continuationPdf(vec3 p,SurfaceBsdf b,vec3 wi){
    if(dot(b.n,wi)<=0. || dot(b.shadingNormal,wi)<=0.)return 0.;
    float density=bsdfPdf(b,wi);
#ifdef PRISM_PG
    PathGuide g=readGuide(previousCell(p,b.n),b.n);
    float total=dot(g.mass,vec3(1));
    if(total>0.){
        float guided=0.;
        for(int k=0;k<3;k++){
            if(g.mass[k]<=0.)continue;
            float a=guideExponent(g.mass[k],g.resultant[k]);
            guided+=g.mass[k]*(a+1.)/twoPi*pow(max(0.,dot(g.axes[k],wi)),a);
        }
        density=mix(density,guided/total,guideShare(total));
    }
#endif
    return density;
}
vec3 continuationSample(vec3 p,SurfaceBsdf b,vec2 u){
#ifdef PRISM_PG
    PathGuide g=readGuide(previousCell(p,b.n),b.n);
    float total=dot(g.mass,vec3(1)),share=guideShare(total);
    if(u.x<share){
        float x=u.x*total/share;
        for(int k=0;k<3;k++){
            if(x<g.mass[k]){
                float exponent=guideExponent(g.mass[k],g.resultant[k]);
                float z=pow(x/g.mass[k],1./(exponent+1.));
                vec3 axis=g.axes[k];
                vec2 tangent=vec2(cos(twoPi*u.y),sin(twoPi*u.y))*sqrt(max(0.,1.-z*z));
                return axis*z+tangentFrame(axis)*tangent;
            }
            x-=g.mass[k];
        }
        return b.n;
    }
    u.x=(u.x-share)/(1.-share);
#endif
    return sampleBsdf(b,u);
}
