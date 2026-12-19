// Online proposal for the first surface vertex. Each cell stores two
// direct light scores and an eight-bin histogram of continuation energy
// in equal projected-solid-angle sectors. Never use it as radiance.
uint directionKey(vec3 p,vec3 n,uint region){
    uvec3 block=uvec3(ivec3(floor(p)));
    vec3 a=abs(n);
    int axis=a.x>=max(a.y,a.z)?0:(a.y>=a.z?1:2);
    uint face=uint(axis)*2u+(n[axis]<0.?1u:0u);
    uint key=hash(block.x*0x9e3779b9u^block.y*0x85ebca6bu^block.z*0xc2b2ae35u^
                  (face+1u)*0x27d4eb2du^region*0x165667b1u);
    return max(key,1u);
}

uint directionCell(uint key,bool previous){
    uint bank=uint(camera.historyState&1)^(previous?1u:0u);
    return 3u*(bank*PRISM_GUIDE_CELLS+(key&(PRISM_GUIDE_CELLS-1u)));
}

uvec4 previousGuide(uint key){
    if(camera.historyState<2)return uvec4(0);
    uvec4 header=historyRecords[directionCell(key,true)];
    return header.x==key?header:uvec4(0);
}

// A dropped observation or hash collision can change future proposal
// quality only. Quantization, saturation and sparse training never modify
// the path estimate or the probability used to divide it.
uint trainingMass(vec3 v){
    float energy=dot(abs(v),vec3(.2126,.7152,.0722));
    return energy>0.?uint(ceil(min(255.,energy*512.))):0u;
}
uvec2 directMass;

bool trainingPixel(ivec2 pixel,uint index){
    uint spp=camera.samplesAndWitness&255u;
    if(index!=(camera.seed-1u)*spp)return false;
    uvec2 tile=uvec2(pixel)>>2u;
    uint sampleId=hash(tile.x*0x68bc21ebu^tile.y*0x02e5be93u^camera.seed)&15u;
    return uint((pixel.x&3)+4*(pixel.y&3))==sampleId;
}

int directionBin(vec3 n,vec3 wi){
    vec2 uv=transpose(tangentFrame(n))*wi;
    int quadrant=uv.y>=0.?(uv.x>=0.?0:1):(uv.x<0.?2:3);
    float cosine=dot(n,wi);
    return quadrant+(cosine*cosine<.5?4:0);
}

void learnDirection(uint key,int bin,vec3 suffix){
    uint at=directionCell(key,false);
    uint owner=atomicCompSwap(historyRecords[at].x,0u,key);
    if(owner!=0u && owner!=key)return;
    atomicAdd(historyRecords[at].y,1u);
    if(directMass.x>0u)atomicAdd(historyRecords[at].z,directMass.x);
    if(directMass.y>0u)atomicAdd(historyRecords[at].w,directMass.y);
    uint mass=trainingMass(suffix);
    if(mass>0u)atomicAdd(historyRecords[at+1u+uint(bin/4)][bin&3],mass);
}

float guideConfidence(uint observations){
    return .625*float(observations)/(float(observations)+8.);
}

// One private proposal is shared by all light PDFs and the continuation
// at this vertex. The next vertex starts with a zero guiding share.
struct DirectionalGuide {vec4 inner,outer;float share;};
DirectionalGuide directionGuide;

// Return the same header for light selection, even when only the direct
// scores have observations and the continuation histogram is still empty.
uvec4 selectGuide(vec3 p,vec3 n,uint region,int depth){
    directionGuide.share=0.;
    if(depth!=0)return uvec4(0);
    directMass=uvec2(0);
    uint key=directionKey(p,n,region);
    uvec4 prior=previousGuide(key);
    if(prior.y==0u)return prior;
    uint at=directionCell(key,true);
    vec4 inner=vec4(historyRecords[at+1u]),outer=vec4(historyRecords[at+2u]);
    float total=dot(inner+outer,vec4(1));
    if(total>0.)directionGuide=DirectionalGuide(inner/total,outer/total,guideConfidence(prior.y));
    return prior;
}

float continuationPdf(vec3 p,SurfaceBsdf b,vec3 wi){
    float natural=bsdfPdf(b,wi);
    if(directionGuide.share<=0.)return natural;
    int bin=directionBin(b.n,wi);
    float mass=bin<4?directionGuide.inner[bin]:directionGuide.outer[bin-4];
    float guided=8.*mass*max(0.,dot(b.n,wi))*invPi;
    return mix(natural,guided,directionGuide.share);
}

vec3 continuationSample(vec3 p,SurfaceBsdf b,vec2 u){
    if(u.x>=directionGuide.share){
        u.x=clamp((u.x-directionGuide.share)/(1.-directionGuide.share),0.,.99999994);
        return sampleBsdf(b,u);
    }
    float x=u.x/directionGuide.share;
    float innerMass=dot(directionGuide.inner,vec4(1));
    bool outer=x>=innerMass;
    if(outer)x-=innerMass;
    vec4 mass=outer?directionGuide.outer:directionGuide.inner;
    int quadrant=0;
    while(quadrant<3 && x>=mass[quadrant]){
        x-=mass[quadrant];
        quadrant++;
    }
    float remapped=clamp(x/max(1.e-20,mass[quadrant]),0.,.99999994);
    float phi=(float(quadrant)+remapped)*(.25*twoPi);
    float radial2=.5*(u.y+(outer?1.:0.));
    vec2 xy=sqrt(radial2)*vec2(cos(phi),sin(phi));
    return tangentFrame(b.n)*xy+b.n*sqrt(1.-radial2);
}
