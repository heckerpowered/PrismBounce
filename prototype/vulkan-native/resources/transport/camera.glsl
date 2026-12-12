#ifdef PRISM_AREA
// At depth z the thin lens shifts the pinhole film projection by
// aperture * (1/focus - 1/z) in slope space. With a fixed lens draw,
// the difference of the two projections is independent of the film draw.
// Adding it on the 16-bit torus makes the mapping a permutation.
struct FilmMotion { vec2 pinhole,aperture; };
FilmMotion filmMotion(CameraRay ray){
    int base=historyBase(1-writeBank());
    vec4 eye=uintBitsToFloat(historyRecords[base]),fwd=uintBitsToFloat(historyRecords[base+1]);
    vec3 right=uintBitsToFloat(historyRecords[base+2].xyz);
    vec3 up=uintBitsToFloat(historyRecords[base+3].xyz);
    if(all(equal(eye,camera.eyeFov)) && all(equal(fwd,camera.forwardAspect)) &&
       all(equal(right,camera.right.xyz)) && all(equal(up,camera.up.xyz)))
        return FilmMotion(vec2(0),vec2(0));
    vec3 d=ray.hit?ray.surface.point-eye.xyz:ray.direction;
    float oldZ=dot(d,fwd.xyz);
    vec2 size=vec2(imageSize(outputImage));
    vec2 oldScale=.5*size/(eye.w*vec2(fwd.w,1.));
    vec2 scale=.5*size/(camera.eyeFov.w*vec2(camera.forwardAspect.w,1.));
    vec2 xy=vec2(dot(d,right),dot(d,up));
    vec2 previous=.5*size+oldScale*xy/oldZ;
    float depth=ray.hit?dot(ray.surface.point-ray.origin,camera.forwardAspect.xyz):1.;
    float oldDefocus=1./focusDistance()-(ray.hit?1./oldZ:0.);
    float defocus=1./focusDistance()-(ray.hit?1./max(1.e-6,depth):0.);
    return FilmMotion(jitter()-fract(previous),scale*defocus-oldScale*oldDefocus);
}
uint shiftedFilm(uvec2 sampleBits,FilmMotion motion){
    vec2 shift=motion.pinhole+motion.aperture*apertureOffset(unitSquare16(sampleBits.y));
    uvec2 xy=uvec2(sampleBits.x,sampleBits.x>>16u);
    xy=(xy+uvec2(round(fract(shift)*65536.)))&65535u;
    return xy.x|(xy.y<<16u);
}
#endif
CameraRay resampleCamera(CameraRay pinhole,uint stream,out float correction,out uvec2 coordinates){
    coordinates=uvec2(0);
    correction=1.;
#ifdef PRISM_AREA
    ivec2 sources=sourceTiles(pinhole);
    float sum=0.,selected=1.,groups=0.;
    CameraRay choice=pinhole;
    uvec4 saved=uvec4(0);
    uint rng=hash(stream^0xa35d1a87u);
    FilmMotion motion;
    // sourceTiles guarantees a positive reprojection depth for valid sources.
    if(any(greaterThanEqual(sources,ivec2(0))))motion=filmMotion(pinhole);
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
            samples.x=shiftedFilm(old.xy,motion);
            age=old.w+1u;
            weight=uintBitsToFloat(old.z);
        }
        CameraRay ray=lensRay(pinhole.pixel,unitSquare16(samples.x),unitSquare16(samples.y));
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
