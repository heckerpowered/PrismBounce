// Direct and specular manifold samples share an endpoint and an ordered
// interface tuple. Keep the straight path disjoint from the glass partition.
struct DirectReservoir {
    uvec3 endpoint;
    uvec2 planes;
    vec3 estimate;
    float target,sum,count;
    uint age;
};
DirectReservoir emptyDirect(){
    return DirectReservoir(uvec3(0),uvec2(0),vec3(0),1.,0.,0.,0u);
}

vec3 evaluateConnection(PathWeight throughput,vec3 p,Diffuse bsdf,EmitterPoint light,uvec2 planes){
    vec3 wi=light.p-p;
    float d=length(wi);
    if(d<1.e-5)return vec3(0);
    wi/=d;
    if(planes.x!=0u){
        vec3 transfer;
        if(!connectSpecularEmitter(p,light.p,light.normal,planes,wi,transfer))return vec3(0);
        return illuminate(throughput,bsdf,wi,light.radiance*transfer);
    }
    float facing=-dot(light.normal,wi);
    if(facing<=0. || dot(bsdf.n,wi)<=0. || shadowBlocked(p,light.p,light.normal))return vec3(0);
    float areaToSolidAngle=facing/(d*d);
    float density=lightAreaPdf(light.triangle,light.uv,light.p,p,bsdf.n)/areaToSolidAngle;
    float weight=prismEmitterPowerWeight(density,continuationPdf(p,bsdf,wi));
    return illuminate(throughput,bsdf,wi,light.radiance)*(areaToSolidAngle*airTransmittance(p,wi,d)*weight);
}
void updateDirect(inout DirectReservoir r,PathWeight throughput,vec3 p,Diffuse b,uvec4 record,uvec2 planes,float count,uint age,
                  bool propose,inout uint rng){
    r.count+=count;
    if(record.w==0u)return;
    EmitterPoint light=emitterAt(record.x,uintBitsToFloat(record.yz));
    float inverseDensity=uintBitsToFloat(record.w);
    uint planeCount=material[glassTable()];
    if(propose){
        float pmf;
        planes=proposeConnection(p,light.p,true,planeCount,rng,pmf);
        inverseDensity/=pmf;
    }
    vec3 estimate=evaluateConnection(throughput,p,b,light,planes);
    // A formerly occluded path must retain support at its new receiver.
    float target=max(1.e-6*basePathPmf(planes,planeCount)*pathTarget(light.radiance),pathTarget(abs(estimate)));
    float weight=count*target*inverseDensity;
    if(weight<=0. || isnan(weight) || isinf(weight))return;
    r.sum+=weight;
    if(sample01(rng)*r.sum<weight){
        r.target=target;
        r.estimate=estimate;
        r.endpoint=record.xyz;
        r.planes=planes;
        r.age=age;
    }
}
uvec4 encodeDirect(DirectReservoir r){
    float correction=r.sum/(max(r.count,1.)*r.target);
    return uvec4(r.endpoint,floatBitsToUint(correction));
}
uvec4 encodePartition(DirectReservoir r){
    return uvec4(r.planes,min(8u,uint(r.count)),r.age);
}
void reuseDirect(inout DirectReservoir r,PathWeight throughput,vec3 p,Diffuse b,uvec4 endpoint,uvec4 meta,inout uint rng){
    if(meta.z==0u || meta.w>=12u)return;
#ifndef PRISM_SMS
    if(material[glassTable()]>0u)return;
#endif
    updateDirect(r,throughput,p,b,endpoint,meta.xy,float(min(4u,meta.z)),meta.w+1u,false,rng);
}
vec3 finishDirect(DirectReservoir r){
    return r.estimate*(r.sum/(r.target*max(1.,r.count)));
}
void insertEmitter(inout DirectReservoir r,PathWeight throughput,vec3 p,Diffuse b,uint seed,inout uint rng){
    EmitterPoint light;
    bool valid=sampleEmitter(p,b.n,sobol(seed,0xdc35be3du),light);
    uvec4 endpoint=uvec4(0);
    if(valid)endpoint=uvec4(light.triangle,floatBitsToUint(light.bary),floatBitsToUint(1./light.areaPdf));
    updateDirect(r,throughput,p,b,endpoint,uvec2(0),1.,0u,true,rng);
}

// The first DI proposal is also the direct stratum of the joint PT stream.
// It must be replayable before any receiver- or history-dependent selections.
vec3 directStratum(vec3 p,Diffuse b,uvec2 seeds,out DirectReservoir r){
    r=emptyDirect();
    if(PRISM_EMITTER_WORD(3u)==0u)return vec3(0);
    uint rng=hash(seeds.y^0x250e273bu);
    insertEmitter(r,initialWeight(seeds.y),p,b,seeds.x,rng);
    return finishDirect(r);
}

vec3 resampleDirect(CameraRay ray,Diffuse b,ivec2 sources,uvec2 seeds,out DirectReservoir r,out vec3 fresh){
    vec3 p=surfaceOrigin(ray.surface);
    fresh=directStratum(p,b,seeds,r);
    if(PRISM_EMITTER_WORD(3u)==0u)return vec3(0);
    PathWeight throughput=initialWeight(seeds.y);
    uint rng=hash(seeds.x^0xb5301d0fu);
    insertEmitter(r,throughput,p,b,seeds.x+1u,rng);
#ifdef PRISM_GRID
    uint cell=gridIndex(p);
    if(cell!=0xffffffffu){
        uint slot=4u*cell+uint(4.*sample01(rng));
        updateDirect(r,throughput,p,b,loadSpatial(GRID_START+4u*slot),uvec2(0),1.,0u,true,rng);
    }
#endif
#ifdef PRISM_DI
    for(int i=0;i<2;i++){
        if(sources[i]<0)continue;
        int src=sources[i]+DI_SLOT;
        reuseDirect(r,throughput,p,b,historyRecords[src],historyRecords[src+1],rng);
    }
#ifdef PRISM_PERSIST
    uint at=previousCell(p,b.n);
    if(at!=0u)reuseDirect(r,throughput,p,b,loadSpatial(at+4u),loadSpatial(at+8u),rng);
#endif
#endif
    if(tileLeader(ray.pixel)){
        int dst=destination(ray.pixel)+DI_SLOT;
        historyRecords[dst]=encodeDirect(r);
        historyRecords[dst+1]=encodePartition(r);
    }
    vec3 result=finishDirect(r);
#ifdef PRISM_NEE_AT
    recordLight(ray.pixel,r.endpoint.x,pathTarget(abs(result)));
#endif
    return result;
}

void publishWorld(vec3 p,vec3 n,DirectReservoir direct,uvec4 path,vec3 direction,float energy){
    uint key=worldKey(p,n),at=worldAddress(key,writeBank());
    // Readers only touch the other bank. The first writer to claim a cell
    // owns all of its words until the dispatch has completed.
    if(atomicCompSwap(spatial[at],0u,1u)!=0u)return;
    spatial[at+1u]=key;
    spatial[at+2u]=camera.seed;
    spatial[at+3u]=encodeNormal(n);
    storeSpatial(at+4u,encodeDirect(direct));
    storeSpatial(at+8u,encodePartition(direct));
    storeSpatial(at+12u,path);
#ifdef PRISM_PG
    fitGuide(at,previousCell(p,n),n,direction,energy);
#endif
}
