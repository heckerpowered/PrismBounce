// Film and lens samples live in [0,1)^4. Translation modulo one keeps the
// receiver's film density unchanged when moving between neighboring pixels.
CameraRay resampleCamera(CameraRay pinhole,uint stream,out float correction,out uvec2 coordinates){
    coordinates=uvec2(0);
    correction=1.;
#ifdef PRISM_AREA
    ivec2 sources=sourceTiles(pinhole);
    float sum=0.,selected=1.,groups=0.;
    CameraRay choice=pinhole;
    uvec4 saved=uvec4(0);
    uint rng=hash(stream^0xa35d1a87u);
    vec2 shift=vec2(0);
    if(pinhole.hit && haveHistory()){
        int start=historyBase(1-writeBank());
        vec4 eye=uintBitsToFloat(historyRecords[start]),fwd=uintBitsToFloat(historyRecords[start+1]);
        vec3 d=pinhole.surface.point-eye.xyz;
        vec2 v=vec2(dot(d,uintBitsToFloat(historyRecords[start+2].xyz))/fwd.w,
                    dot(d,uintBitsToFloat(historyRecords[start+3].xyz)));
        vec2 projected=.5+.5*v/(eye.w*max(.0001,dot(d,fwd.xyz)));
        shift=jitter()-fract(projected*vec2(imageSize(outputImage)));
    }
    for(int i=0;i<4;i++){
        uvec2 samples;
        float weight=1.;
        uint age=0u;
        if(i<2){
            samples=uvec2(hash(stream+uint(2*i)),hash(stream+uint(2*i+1)));
        }else{
            if(sources[i-2]<0)continue;
            uvec4 old=historyRecords[sources[i-2]+AREA_SLOT];
            if(old.z==0u || old.w>=6u)continue;
            samples=old.xy;
            samples.x=packUnorm2x16(fract(unpackUnorm2x16(samples.x)+shift));
            age=old.w+1u;
            weight=uintBitsToFloat(old.z);
        }
        CameraRay ray=lensRay(pinhole.pixel,unpackUnorm2x16(samples.x),unpackUnorm2x16(samples.y));
        float target=.025+pilot(ray,hash(stream^0xc9126a0u));
        float w=target*weight;
        sum+=w;
        groups+=1.;
        if(sample01(rng)*sum<w){
            choice=ray;
            selected=target;
            saved=uvec4(samples,0u,age);
        }
    }
    correction=sum/(groups*selected);
    coordinates=saved.xy;
    saved.z=floatBitsToUint(correction);
    if(tileLeader(pinhole.pixel))historyRecords[destination(pinhole.pixel)+AREA_SLOT]=saved;
    return choice;
#else
    return pinhole;
#endif
}

#ifdef PRISM_SSS
vec3 resampleSubsurface(CameraRay ray,ivec2 sources,uint stream,float radius){
    uint group=subsurfaceGroup(ray.surface.triangle);
    uint rng=hash(stream^0x3647105u);
    float sum=0.,target=1.,groups=0.;
    vec3 result=vec3(0);
    uvec4 selected=uvec4(0);
    for(int i=0;i<4;i++){
        uint seed=hash(stream+uint(i)),age=0u;
        float weight=1.;
        if(i>=2){
            if(sources[i-2]<0)continue;
            uvec4 prior=historyRecords[sources[i-2]+SSS_SLOT];
            if(prior.w!=group || prior.y==0u || prior.z>=6u)continue;
            seed=prior.x;
            weight=uintBitsToFloat(prior.y);
            age=prior.z+1u;
        }
        vec3 estimate=diffuseExit(ray,radius,group,seed);
        float value=indirectTarget(estimate);
        sum+=value*weight;
        groups+=1.;
        if(sample01(rng)*sum<value*weight){
            result=estimate;
            target=value;
            selected=uvec4(seed,0u,age,group);
        }
    }
    selected.y=floatBitsToUint(sum/(groups*target));
    if(tileLeader(ray.pixel))historyRecords[destination(ray.pixel)+SSS_SLOT]=selected;
    return result*(sum/(groups*target));
}
#endif
