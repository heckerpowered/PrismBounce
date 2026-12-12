// Film and lens samples live in [0,1)^4. Translation modulo one keeps the
// receiver's film density unchanged when moving between neighboring pixels.
CameraRay lensRay(ivec2 pixel,vec2 film,vec2 lens){
    vec3 direction=cameraDirection(pixel,film);
    float radius=uintBitsToFloat(material[transportTable()+6u]);
    float focus=uintBitsToFloat(material[transportTable()+7u]);
    float phi=twoPi*lens.x;
    vec3 offset=radius*sqrt(lens.y)*(cos(phi)*camera.right.xyz+sin(phi)*camera.up.xyz);
    vec3 target=direction*(focus/max(.0001,dot(direction,camera.forwardAspect.xyz)));
    return cameraSegment(pixel,camera.eyeFov.xyz+offset,normalize(target-offset));
}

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

// Diffusion-profile sampling with a bounded material probe. A disk seed replays
// at the current entry point and the discrete exit is selected uniformly.
vec3 diffuseExit(CameraRay ray,float radius,uint seed){
    Hit entry=ray.surface;
    float phi=twoPi*sample01(seed);
    float truncated=1.-exp(-8.);
    float radial=-radius*log(max(.0001,1.-truncated*sample01(seed)));
    vec3 center=entry.point+tangentFrame(entry.normal)*(radial*vec2(cos(phi),sin(phi)));
    vec3 start=center+8.*radius*entry.normal;
    float t=0.;
    uint count=0u;
    PrismMeshHit selected;
    for(int i=0;i<12;i++){
        PrismMeshHit candidate;
        if(!prismMeshTrace(start,-entry.normal,t,16.*radius,candidate))break;
        t=candidate.t+max(1.e-5,candidate.t*1.e-6);
        if(candidate.materialId!=entry.id)continue;
        count++;
        if(sample01(seed)*float(count)<1.)selected=candidate;
    }
    if(count==0u)return vec3(0);
    vec3 wo=selected.geometricNormal;
    Hit exitHit=decodeTriangle(selected.triangle,selected.bary,-wo);
    float chord=distance(entry.point,exitHit.point);
    float projection=abs(dot(wo,entry.normal));
    if(projection<1.e-5 || chord>8.*radius)return vec3(0);
    float ratio=exp((radial-chord)/radius)*max(radial,1.e-6)/max(chord,1.e-6);
    // The area PDF includes the projection and the uniform exit selection.
    CameraRay exitRay=CameraRay(ray.pixel,-wo,true,exitHit,0.,surfaceOrigin(exitHit));
    return tracePath(exitRay,false,seed,seed,0x51b7d22bu)*(float(count)*ratio/projection);
}
vec3 resampleSubsurface(CameraRay ray,ivec2 sources,uint stream,float radius){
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
            if(prior.w!=ray.surface.id || prior.y==0u || prior.z>=6u)continue;
            seed=prior.x;
            weight=uintBitsToFloat(prior.y);
            age=prior.z+1u;
        }
        vec3 estimate=diffuseExit(ray,radius,seed);
        float value=indirectTarget(estimate);
        sum+=value*weight;
        groups+=1.;
        if(sample01(rng)*sum<value*weight){
            result=estimate;
            target=value;
            selected=uvec4(seed,0u,age,ray.surface.id);
        }
    }
    selected.y=floatBitsToUint(sum/(groups*target));
    if(tileLeader(ray.pixel))historyRecords[destination(ray.pixel)+SSS_SLOT]=selected;
    return result*(sum/(groups*target));
}
