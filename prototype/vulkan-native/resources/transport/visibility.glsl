// Plane 0 holds primitive and barycentrics, plane 1 carries the filtered
// material value and frontier attenuation. Planes 2 and 3 are color history.
vec3 cameraDirection(ivec2 pixel,vec2 sampleOffset){
    vec2 uv=2.*(vec2(pixel)+sampleOffset)/vec2(imageSize(outputImage))-1.;
    return normalize(camera.forwardAspect.xyz+camera.eyeFov.w*
        (uv.x*camera.forwardAspect.w*camera.right.xyz+uv.y*camera.up.xyz));
}
vec2 jitter(){
    return (vec2(camera.jitter&65535u,camera.jitter>>16u)+.5)/65536.;
}
uint surfaceKey(CameraRay ray){return ray.hit?ray.surface.triangle+1u:0u;}

CameraRay visibleRay(ivec2 p){
    uvec4 v=pixels[frameAddress(p)];
    vec4 attributes=uintBitsToFloat(pixels[pixelPlane(1,p)]);
    vec3 d=cameraDirection(p,jitter());
    Hit h;
    if(v.x!=0u){
        h.triangle=v.x-1u;
        if(v.x==0xffffffffu){
            h.id=0xffffffffu;
            h.point=camera.eyeFov.xyz+uintBitsToFloat(v.w)*d;
            h.normal=decodeNormal(v.y);
            h.geometricNormal=h.normal;
            h.uv=vec2(0);
            h.bary=vec2(0);
            h.surface=PrismMaterialSample(attributes.rgb,1.,0,0u,0u);
        }else{
            uint at=meshTriangle(h.triangle);
            h.id=PRISM_MESH_WORD(at+15u);
            h.bary=uintBitsToFloat(v.yz);
            h.point=trianglePoint(h.triangle,h.bary);
            vec3 a=prismReadMeshVec3(at);
            h.geometricNormal=normalize(cross(prismReadMeshVec3(at+3u)-a,prismReadMeshVec3(at+6u)-a));
            h.normal=dot(h.geometricNormal,d)>0.?-h.geometricNormal:h.geometricNormal;
            vec2 uv=prismReadMeshVec2(at+9u);
            h.uv=uv+uvEdges(at,uv)*h.bary;
            uint m=4u+8u*h.id;
            h.surface=PrismMaterialSample(attributes.rgb,1.,int(PRISM_MATERIAL_WORD(m+3u)),
                PRISM_MATERIAL_WORD(m+5u),PRISM_MATERIAL_WORD(m+6u));
        }
    }
    return CameraRay(p,d,v.x!=0u,h,attributes.w,camera.eyeFov.xyz);
}

bool reproject(CameraRay ray,out ivec2 previous,out float z){
    if(!haveHistory())return false;
    int base=historyBase(1-writeBank());
    vec4 eye=uintBitsToFloat(historyRecords[base]);
    vec4 forward=uintBitsToFloat(historyRecords[base+1]);
    vec3 delta=ray.hit?ray.surface.point-eye.xyz:ray.direction;
    z=dot(delta,forward.xyz);
    if(z<=0.)return false;
    vec2 proj=vec2(dot(delta,uintBitsToFloat(historyRecords[base+2].xyz))/forward.w,
                   dot(delta,uintBitsToFloat(historyRecords[base+3].xyz)));
    vec2 uv=.5+.5*proj/(z*eye.w);
    if(any(lessThan(uv,vec2(0))) || any(greaterThanEqual(uv,vec2(1))))return false;
    previous=ivec2(uv*vec2(imageSize(outputImage)));
    return true;
}

// Pairing is an involution, so each tile has exactly one reciprocal spatial partner.
ivec2 pairedTile(ivec2 tile){
    uint bits=hash(camera.seed^0xa273831du);
    int axis=int(bits&1u),shift=int((bits>>1u)&1u);
    tile[axis]=((tile[axis]+shift)^1)-shift;
    return tile;
}
int compatibleTile(CameraRay ray,ivec2 tile,float z){
    if(any(lessThan(tile,ivec2(0))) || any(greaterThanEqual(tile,tileCount())))return -1;
    int at=tileRecord(tile,1-writeBank());
    uvec4 record=historyRecords[at];
    if(record.w==0u || (record.x==0u)!=(!ray.hit))return -1;
    if(!ray.hit)return at;
    if(dot(decodeNormal(record.y),ray.surface.normal)<.92 ||
       abs(uintBitsToFloat(record.z)-z)>max(.12,.05*z))return -1;
    return at;
}
ivec2 sourceTiles(CameraRay ray){
    ivec2 previous;
    float z;
    if(!reproject(ray,previous,z))return ivec2(-1);
    ivec2 tile=previous/tileWidth();
#if defined(PRISM_GRADIENT) && !defined(PASS_VISIBILITY)
    uvec4 gradient=historyRecords[destination(ray.pixel)+GRADIENT_SLOT];
    if(gradient.w>1u && uintBitsToFloat(gradient.z)>.5)return ivec2(-1);
#endif
    return ivec2(compatibleTile(ray,tile,z),compatibleTile(ray,pairedTile(tile),z));
}

#ifdef PASS_VISIBILITY
vec3 texelAt(uint id,ivec2 texel,ivec2 size){
    vec2 uv=(vec2(clamp(texel,ivec2(0),size-1))+.5)/vec2(size);
    return prismSampleNativeMaterial(id,uv).albedo;
}
vec3 collaborativeColor(bool valid,Hit h){
    uint id=valid?h.id:0xffffffffu;
    if(id==0xffffffffu)return valid?h.surface.albedo:vec3(0);
#if defined(PRISM_COLLABORATIVE)
    uint m=4u+8u*id;
    ivec2 size=ivec2(PRISM_MATERIAL_WORD(m),PRISM_MATERIAL_WORD(m+1u));
    vec2 pos=clamp(h.uv,vec2(0),vec2(1))*vec2(size)-.5;
    ivec2 base=ivec2(floor(pos));
    vec2 f=fract(pos);
    uint lane=gl_SubgroupInvocationID,first=lane&~3u;
    uvec4 live=subgroupBallot(true);
    // Assign the four taps to four cooperating lanes. Only use fetched
    // results when all four lanes address the same material and footprint.
    bool full=((live[first>>5u]>>(first&31u))&15u)==15u;
    if(full){
        uint leaderId=subgroupShuffle(id,first);
        ivec2 leaderBase=subgroupShuffle(base,first);
        uvec4 matching=subgroupBallot(id==leaderId && all(equal(base,leaderBase)));
        if(((matching[first>>5u]>>(first&31u))&15u)==15u){
            ivec2 tap=ivec2(lane&1u,(lane>>1u)&1u);
            vec3 value=texelAt(id,base+tap,size);
            return mix(mix(subgroupShuffle(value,first),subgroupShuffle(value,first+1u),f.x),
                       mix(subgroupShuffle(value,first+2u),subgroupShuffle(value,first+3u),f.x),f.y);
        }
    }
    return mix(mix(texelAt(id,base,size),texelAt(id,base+ivec2(1,0),size),f.x),
               mix(texelAt(id,base+ivec2(0,1),size),texelAt(id,base+1,size),f.x),f.y);
#else
    return prismSampleNativeMaterial(id,h.uv).albedo;
#endif
}

#endif

// Re-shade a sparse set of receivers with the *previous* random numbers.
// Changing Monte Carlo noise should not, on its own, force dense sampling.
float pilot(CameraRay ray,uint seed){
    if(!ray.hit)return pathTarget(skyLight(ray.origin,ray.direction,true))*camera.skyScale;
    Hit h=ray.surface;
    vec3 p=surfaceOrigin(h);
    Diffuse b=Diffuse(h.normal,-ray.direction,h.surface.albedo*.86,materialRoughness(h.id));
    vec3 wi,sun=sampleSun(seed);
    vec3 incident=distantLight(p,sun,true,seed,wi);
    vec3 estimate=reflected(b,wi)*incident;
    EmitterPoint l;
    if(sampleEmitter(p,b.n,sobol(seed,0x3a90ba34u),l))estimate+=estimateDirect(p,b,l,seed);
    return pathTarget(estimate);
}
#ifdef PASS_VISIBILITY
void visibilityPass(){
    ivec2 pixel=ivec2(gl_GlobalInvocationID.xy);
    if(any(greaterThanEqual(pixel,imageSize(outputImage))))return;
    CameraRay ray=cameraSegment(pixel,cameraDirection(pixel,jitter()));
    vec3 color=collaborativeColor(ray.hit,ray.surface);
    uvec4 v=uvec4(0);
    float z=0.;
    uint normal=0u;
    if(ray.hit){
        ray.surface.surface.albedo=color;
        vec3 delta=ray.surface.point-ray.origin;
        z=dot(delta,camera.forwardAspect.xyz);
        normal=encodeNormal(ray.surface.normal);
        v=uvec4(surfaceKey(ray),floatBitsToUint(ray.surface.bary),floatBitsToUint(length(delta)));
        if(ray.surface.id==0xffffffffu)v.y=normal;
    }
    pixels[frameAddress(pixel)]=v;
    pixels[pixelPlane(1,pixel)]=floatBitsToUint(vec4(color,ray.frontierTau));
    if(!tileLeader(pixel))return;
    int dst=destination(pixel);
    if(all(equal(pixel,ivec2(0))))publishCamera(historyBase(writeBank()));
    historyRecords[dst]=uvec4(v.x,normal,floatBitsToUint(z),1u);
    for(int i=1;i<HISTORY_STRIDE;i++)historyRecords[dst+i]=uvec4(0);
#ifdef PRISM_GRADIENT
    int src=sourceTiles(ray).x;
    uint seed=hash(frameAddress(pixel)^hash(camera.seed));
    uvec4 previous=uvec4(0);
    if(src>=0 && historyRecords[src].x==v.x)previous=historyRecords[src+GRADIENT_SLOT];
    if(previous.w!=0u && previous.w<8u)seed=previous.x;
    float intensity=pilot(ray,seed);
    float old=uintBitsToFloat(previous.y);
    float gradient=previous.w==0u || previous.w>=8u ? 1. : abs(intensity-old)/(.005+max(intensity,old));
    historyRecords[dst+GRADIENT_SLOT]=uvec4(seed,floatBitsToUint(intensity),floatBitsToUint(gradient),1u+previous.w%8u);
#endif
}
#endif
