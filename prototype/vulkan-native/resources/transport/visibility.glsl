// Plane 0 holds primitive and barycentrics, plane 1 carries the filtered
// material value and frontier attenuation. Planes 2 and 3 are color history.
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
    return projectHistory(ray.hit?ray.surface.point:ray.direction,!ray.hit,previous,z);
}
#ifdef PRISM_SPATIAL
// One immutable same-frame stream follows the two history banks. It is
// complete before any strip starts, including both sides of a strip edge.
const int CURRENT_DI=0, CURRENT_META=1, CURRENT_PT=2, CURRENT_LIGHT=3;
const int CURRENT_END=4, CURRENT_PREFIX=5;
int spatialRecord(ivec2 tile){
    return historyBase(2)+SPATIAL_STRIDE*(tile.y*tileCount().x+tile.x);
}
int selfRecord(ivec2 pixel){return spatialRecord(pixel/tileWidth());}
bool canUseLeader(ivec2 pixel){
#ifdef PRISM_AREA
    return false; // The sampled film and lens can hit a different primary.
#else
    return tileLeader(pixel);
#endif
}
int spatialPartner(CameraRay ray){
    ivec2 tile=pairedTile(ray.pixel/tileWidth());
    if(any(lessThan(tile,ivec2(0))) || any(greaterThanEqual(tile,tileCount())))return -1;
    uvec4 header=historyRecords[tileRecord(tile,writeBank())];
    if(header.x==0u)return -1;
    float z=dot(ray.surface.point-camera.eyeFov.xyz,camera.forwardAspect.xyz);
    float otherDepth=uintBitsToFloat(header.z);
    if(dot(decodeNormal(header.y),ray.surface.normal)<.92 ||
       abs(otherDepth-z)>max(.12,.05*max(z,otherDepth)))return -1;
    return spatialRecord(tile);
}
#endif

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
    if(gradient.w!=0u && uintBitsToFloat(gradient.z)>.5)return ivec2(-1);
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
    if(h.id!=0xffffffffu && dot(h.geometricNormal,-ray.direction)>0.)estimate+=prismEmittedRadiance(h.id,h.uv);
    EmitterPoint l;
    if(sampleEmitter(p,b.n,sobol(seed,0x3a90ba34u),l))estimate+=estimateDirect(initialWeight(seed),p,b,l,seed);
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
    // Stagger seed rotation across tiles. On a rotation, compare the old
    // seed first and publish a new independent reference for the next frame.
    bool valid=previous.w!=0u;
    uint phase=valid?1u+previous.w%8u:1u+(hash(frameAddress(pixel))&7u);
    float intensity=pilot(ray,valid?previous.x:seed);
    float old=uintBitsToFloat(previous.y);
    float gradient=valid?abs(intensity-old)/(.005+max(intensity,old)):1.;
    if(valid && phase==1u)intensity=pilot(ray,seed);
    else if(valid)seed=previous.x;
    historyRecords[dst+GRADIENT_SLOT]=uvec4(seed,floatBitsToUint(intensity),floatBitsToUint(gradient),phase);
#endif
}
#endif
