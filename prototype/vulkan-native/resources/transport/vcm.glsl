// F2 only. A light path L -> Y supplies a vertex to connect to an eye
// vertex X. Extending it once more gives a photon to merge near X.
// Each photon owns its record. The grid only stores counts and record IDs.
layout(std430,set=0,binding=17) buffer LightPaths { uint lightPaths[]; };
layout(std430,set=0,binding=18) buffer PhotoSamples { vec4 photoSamples[]; };

float mergeRadius(){
    // Squared radius decreases like n^(alpha-1), alpha = 2/3.
    return VCM_RADIUS*pow(float(camera.seed),-1./6.);
}
float mergeArea(){
    float r=mergeRadius();
    return r*r/invPi;
}
const uint BLOCK_OFFSETS=VCM_HASH_SIZE*2u;
const uint PHOTON_IDS=BLOCK_OFFSETS+VCM_BLOCK_SIZE;
uint lightVertex(uint id){return PHOTON_IDS+VCM_PATHS+VCM_VERTEX_WORDS*id;}
vec3 lightVector(uint address){
    return uintBitsToFloat(uvec3(lightPaths[address],lightPaths[address+1u],lightPaths[address+2u]));
}
void storeLightVector(uint address,vec3 value){
    uvec3 bits=floatBitsToUint(value);
    lightPaths[address]=bits.x;
    lightPaths[address+1u]=bits.y;
    lightPaths[address+2u]=bits.z;
}
ivec3 photonCell(vec3 point){return ivec3(floor(point/(2.*mergeRadius())));}
uint photonBucket(ivec3 cell){
    uvec3 c=uvec3(cell);
    uint key=hash(c.x*73856093u ^ c.y*19349663u ^ c.z*83492791u);
    return key&(VCM_HASH_SIZE-1u);
}

struct CameraLink {
    vec3 toEyeVertex;  // Y -> X
    float areaPdf;     // X sampling Y
    float projection;  // solid angle at Y per area at X
    float roughness;
};
CameraLink eyeLink(vec3 wi,float pdf,float d2,vec3 nx,vec3 ny,float roughness){
    float invD2=1./max(1.e-12,d2);
    return CameraLink(-wi,pdf*max(0.,-dot(ny,wi))*invD2,max(0.,dot(nx,wi))*invD2,roughness);
}

// All four techniques use area measure at Y and L. The first two entries
// are the existing NEE and BSDF estimators. Their internal power heuristic
// already splits the camera share, so return its sum and the VC/VM shares.
vec3 connectionWeights(CameraLink link,vec3 y,vec3 ny,vec3 light,vec3 nl,uint triangle,vec2 uv,bool cameraPair){
    vec3 offset=light-y;
    float d2=dot(offset,offset);
    if(d2<1.e-12)return vec3(1,0,0);
    vec3 wi=offset*inversesqrt(d2);
    Diffuse fromLight=Diffuse(ny,wi,vec3(1),link.roughness);
    float scatter=diffusePdf(fromLight,link.toEyeVertex)*link.projection;
    float connections=1.;
    vec2 cameraDensities=vec2(0);
    if(cameraPair){
        float projectedLight=max(0.,-dot(nl,wi))/d2;
        float lightPdf=lightAreaPdf(triangle,uv,light,camera.eyeFov.xyz,vec3(0));
        connections=lightPdf*max(0.,dot(ny,wi))*invPi*projectedLight;
        Diffuse fromEye=Diffuse(ny,link.toEyeVertex,vec3(1),link.roughness);
        cameraDensities=link.areaPdf*vec2(lightAreaPdf(triangle,uv,light,y,ny),
                                            diffusePdf(fromEye,wi)*projectedLight);
    }
    float merges=connections*(float(VCM_PATHS)*mergeArea())*scatter;
    vec4 densities=vec4(cameraDensities,connections,merges);
    float scale=max(max(densities.x,densities.y),max(densities.z,densities.w));
    if(scale<=0.)return vec3(1,0,0);
    densities/=scale;
    densities*=densities;
    return vec3(densities.x+densities.y,densities.zw)/dot(densities,vec4(1));
}

vec3 photoDirect(PathWeight throughput,vec3 p,Diffuse b,CameraLink link,vec3 draws,uint rng){
    EmitterPoint l;
    if(!sampleEmitter(p,b.n,draws,l))return vec3(0);
    float cameraShare=connectionWeights(link,p,b.n,l.p,l.normal,l.triangle,l.uv,true).x;
    // A solved glass pair is outside the ordinary diffuse VC/VM partition.
    return estimateEmitter(throughput,p,b,l,hash(rng^0x1fa29b35u),true,cameraShare);
}

#ifdef PASS_VCM_LIGHT
void traceLightPath(){
    uint id=gl_WorkGroupID.x*64u+gl_LocalInvocationIndex;
    if(id>=VCM_PATHS)return;
    uint at=lightVertex(id);
    lightPaths[at]=0u;
    lightPaths[at+25u]=0u;
    uint rng=hash(id^hash(camera.seed*0xb209a79bu));
    EmitterPoint light;
    float a=sample01(rng),b=sample01(rng),c=sample01(rng);
    if(!sampleEmitter(camera.eyeFov.xyz,vec3(0),vec3(a,b,c),light))return;
    vec3 origin=offsetPlane(light.p,light.normal,1.);
    float u=sample01(rng),v=sample01(rng);
    vec3 d=cosineRay(light.normal,vec2(u,v));
    Hit y;
    if(!trace(origin,d,sceneRayLimit(origin),y))return;
    float lengthLY=distance(origin,y.point);
    if(crossesGlass(origin,d,lengthLY))return;
    // The Lambertian launch PDF cancels the emitter cosine.
    vec3 flux=light.radiance*(airTransmittance(origin,d,lengthLY)/(invPi*light.areaPdf));
    Diffuse materialY=Diffuse(y.normal,-d,y.surface.albedo*.86,materialRoughness(y.id));
    vec3 p=surfaceOrigin(y);
    lightPaths[at]=light.triangle+1u;
    storeLightVector(at+1u,p);
    storeLightVector(at+4u,y.normal);
    storeLightVector(at+7u,materialY.rho);
    lightPaths[at+10u]=floatBitsToUint(materialY.roughness);
    storeLightVector(at+11u,flux);
    lightPaths[at+14u]=floatBitsToUint(light.bary.x);
    lightPaths[at+15u]=floatBitsToUint(light.bary.y);

    u=sample01(rng);v=sample01(rng);
    vec3 next=sampleDiffuse(materialY,vec2(u,v));
    float pdf=diffusePdf(materialY,next);
    if(pdf<=0.)return;
    Hit x;
    if(!trace(p,next,sceneRayLimit(p),x))return;
    float extent=distance(p,x.point);
    vec3 planet;
    aerialPerspective(p,next,extent,planet);
    vec3 incident=flux*reflected(materialY,next)*(planet*airTransmittance(p,next,extent)/pdf);
    storeLightVector(at+16u,x.point);
    storeLightVector(at+19u,x.normal);
    storeLightVector(at+22u,incident);
    uint bucket=photonBucket(photonCell(x.point));
    lightPaths[at+25u]=bucket+1u;
    lightPaths[at+26u]=atomicAdd(lightPaths[bucket],1u);
}
#endif

uint photonList(uint bucket){
    return PHOTON_IDS+lightPaths[BLOCK_OFFSETS+bucket/VCM_BLOCK_SIZE]+lightPaths[VCM_HASH_SIZE+bucket];
}

#if defined(PASS_VCM_SCAN) || defined(PASS_VCM_TOP)
// The first level writes local exclusive offsets and one sum per block.
// Scanning those sums once produces the base of every block's ID list.
shared uint partial[64];
void scanPhotonGrid(){
    uint lane=gl_LocalInvocationIndex;
    uint at=gl_WorkGroupID.x*VCM_BLOCK_SIZE+8u*lane;
#ifdef PASS_VCM_TOP
    uint inputBase=BLOCK_OFFSETS,outputBase=BLOCK_OFFSETS;
#else
    uint inputBase=0u,outputBase=VCM_HASH_SIZE;
#endif
    uint localOffsets[8],total=0u;
    for(uint i=0u;i<8u;i++){
        localOffsets[i]=total;
        total+=lightPaths[inputBase+at+i];
    }
    partial[lane]=total;
    barrier();
    for(uint stride=1u;stride<64u;stride*=2u){
        uint left=lane>=stride?partial[lane-stride]:0u;
        barrier();
        partial[lane]+=left;
        barrier();
    }
    uint offset=partial[lane]-total;
    for(uint i=0u;i<8u;i++)lightPaths[outputBase+at+i]=offset+localOffsets[i];
#ifdef PASS_VCM_SCAN
    if(lane==63u)lightPaths[BLOCK_OFFSETS+gl_WorkGroupID.x]=partial[63];
#endif
}
#endif
#ifdef PASS_VCM_SCATTER
void indexPhoton(){
    uint id=gl_WorkGroupID.x*64u+gl_LocalInvocationIndex;
    if(id>=VCM_PATHS)return;
    uint at=lightVertex(id),key=lightPaths[at+25u];
    if(key==0u)return;
    lightPaths[photonList(key-1u)+lightPaths[at+26u]]=id;
}
#endif

vec3 vertexEstimate(uint at,vec3 x,Diffuse bx,bool first,bool merge){
    if(lightPaths[at]==0u)return vec3(0);
    vec3 y=lightVector(at+1u),ny=lightVector(at+4u);
    vec3 delta=y-x;
    float d2=dot(delta,delta);
    if(d2<1.e-8)return vec3(0);
    vec3 wi=delta*inversesqrt(d2);
    if(dot(wi,bx.n)<=0. || dot(wi,ny)>=0.)return vec3(0);
    uint triangle=lightPaths[at]-1u,record=meshTriangle(triangle);
    vec2 bary=uintBitsToFloat(uvec2(lightPaths[at+14u],lightPaths[at+15u]));
    vec3 light=trianglePoint(triangle,bary),a=prismReadMeshVec3(record);
    vec3 nl=normalize(cross(prismReadMeshVec3(record+3u)-a,prismReadMeshVec3(record+6u)-a));
    vec2 uv=prismReadMeshVec2(record+9u);
    uv+=uvEdges(record,uv)*bary;
    float roughness=uintBitsToFloat(lightPaths[at+10u]);
    CameraLink link=eyeLink(wi,diffusePdf(bx,wi),d2,bx.n,ny,roughness);
    vec3 shares=connectionWeights(link,y,ny,light,nl,triangle,uv,first);
    if(merge){
        vec3 direction=normalize(y-lightVector(at+16u));
        vec3 brdf=reflected(bx,direction)/max(dot(bx.n,direction),1.e-7);
        return shares.z*brdf*lightVector(at+22u);
    }
    // Match the capture's ordinary diffuse continuation policy on X -> Y.
    // Smooth glass connections to L stay in the explicit manifold estimator.
    float extent=sqrt(d2);
    if(traceOccluded(x,wi,0.,extent,cameraRay))return vec3(0);
    vec3 planet;
    aerialPerspective(x,wi,extent,planet);
    Diffuse by=Diffuse(ny,normalize(light-y),lightVector(at+7u),roughness);
    return reflected(bx,wi)*reflected(by,-wi)*lightVector(at+11u)*
        (planet*airTransmittance(x,wi,extent)*shares.y/d2);
}

vec3 connectAndMerge(Hit hit,Diffuse b,bool first,uint stream){
    if(PRISM_EMITTER_WORD(3u)==0u)return vec3(0);
    uint path=hash(stream^0xa0e2841u)&(VCM_PATHS-1u);
    vec3 p=surfaceOrigin(hit);
    vec3 connect=vertexEstimate(lightVertex(path),p,b,first,false);
    float r=mergeRadius();
    vec3 merge=vec3(0);
    // With cell width 2r, the support intersects at most eight cells.
    ivec3 lo=photonCell(hit.point-r),hi=photonCell(hit.point+r);
    for(int z=lo.z;z<=hi.z;z++)for(int y=lo.y;y<=hi.y;y++)for(int x=lo.x;x<=hi.x;x++){
        ivec3 cell=ivec3(x,y,z);
        uint bucket=photonBucket(cell),count=lightPaths[bucket];
        if(count==0u)continue;
        uint list=photonList(bucket),draws=min(VCM_MERGE_LIMIT,count);
        // Iterate the complete bucket when possible. For a crowded bucket
        // take a randomly shifted stratified subset and compensate its mass.
        float stepSize=float(count)/float(draws);
        uint rng=hash(stream^hash(bucket^0x225fd719u));
        float shift=sample01(rng);
        for(uint i=0u;i<draws;i++){
            uint k=count==draws?i:min(count-1u,uint((float(i)+shift)*stepSize));
            uint at=lightVertex(lightPaths[list+k]);
            vec3 location=lightVector(at+16u);
            if(any(notEqual(photonCell(location),cell)))continue;
            vec3 delta=location-hit.point;
            if(dot(delta,delta)>r*r || abs(dot(delta,b.n))>.05*r ||
                dot(lightVector(at+19u),b.n)<.95)continue;
            merge+=stepSize*vertexEstimate(at,p,b,first,true);
        }
    }
    return connect+merge/(mergeArea()*float(VCM_PATHS));
}
