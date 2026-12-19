// One stratified disk + sky estimate per group. In addition to the
// random seed, keep the ordered specular interfaces. A shifted path must
// solve those same constraints at the new surface, including visibility.
const uint DISK_TAG=0x80000000u, SKY_SEED=0x0fffffffu;

vec3 resampleDistantSurface(CameraRay ray,SurfaceBsdf b,PathWeight throughput,ivec2 sources,uint stream){
    if(camera.skyScale<=0.)return vec3(0);
    vec3 p=surfaceOrigin(ray.surface);
    uint count=material[glassTable()];
    uint rng=hash(stream^0x18fb4949u);
    float groups=1.,total=0.,selectedTarget=1.;
    vec3 selected=vec3(0);
    uvec4 record=uvec4(0);
    for(int i=0;i<4;i++){
#ifndef PRISM_SKY
        if(i==1)continue;
#endif
        bool fromDisk=i==0;
        uint age=0u;
        uint seed=hash(stream^(fromDisk?0x7732a91u:0xb34379u))&SKY_SEED;
        uvec2 planes=uvec2(0);
        float inverse=1.;
        if(i>=2){
            int source=sources[i-2];
            if(source<0)continue;
            uvec4 prior=historyRecords[source+SMS_SLOT];
            age=1u+((prior.x>>28u)&7u);
            if(prior.w==0u || age>6u)continue;
            seed=prior.x&SKY_SEED;
            fromDisk=(prior.x&DISK_TAG)!=0u;
            planes=prior.yz;
            inverse=uintBitsToFloat(prior.w);
            groups+=1.;
        }
        // The exterior direction lives in primary sample space. Replaying
        // a portal sample rebuilds its direction and PDF at this receiver.
        uint state=hash(seed^0x12b54e13u);
        float pdf=1.;
        vec3 outside=fromDisk?sampleCelestialDisk(state):sampleEnvironment(p,state,pdf);
        if(i<2){
            float pmf;
            bool valid=pdf>0. && outside.y>0.;
            planes=proposeConnection(p,p+outside*sceneRayLimit(p),valid,count,state,pmf);
            inverse=1./pmf;
        }
        vec3 estimate=vec3(0);
        if(pdf>0. && outside.y>0.){
            vec3 wi;
            PathWeight w=throughput;
            vec3 incident=evaluateDistant(w,p,outside,fromDisk,planes,wi);
            float density=continuationPdf(p,b,wi);
            float mis=planes.x!=0u?1.:prismEmitterPowerWeight(pdf,fromDisk?diskRelativePdf(outside,density):density);
            estimate=illuminate(w,b,wi,incident)*(mis/pdf);
        }
        float target=max(1.e-6*basePathPmf(planes,count),resamplingTarget(estimate));
        float weight=inverse*target;
        if(isnan(weight) || isinf(weight) || weight<=0.)continue;
        total+=weight;
        if(sample01(rng)*total<weight){
            selectedTarget=target;
            selected=estimate;
            record=uvec4(seed|(age<<28u)|(fromDisk?DISK_TAG:0u),planes,0u);
        }
    }
    float correction=total/(groups*selectedTarget);
    record.w=floatBitsToUint(correction);
    if(tileLeader(ray.pixel))historyRecords[destination(ray.pixel)+SMS_SLOT]=record;
    return selected*correction;
}
