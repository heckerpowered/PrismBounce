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
    SurfaceBsdf receiver; // At Y, filtered for the camera, wo points to X
    float areaPdf;     // X sampling Y
    float projection;  // solid angle at Y per area at X
    uint triangle;
    vec2 uv;
};
CameraLink eyeLink(float pdf,float d2,vec3 nx,SurfaceBsdf by,uint triangle,vec2 uv){
    float invD2=1./max(1.e-12,d2);
    return CameraLink(by,pdf*max(0.,dot(by.n,by.wo))*invD2,max(0.,-dot(nx,by.wo))*invD2,triangle,uv);
}

// The photon was emitted before its camera footprint was known. Use the
// same level-zero proposal in both directions of the MIS calculation.
SurfaceBsdf photonProposal(uint triangle,vec2 uv,vec3 ny,vec3 toLight){
    if(triangle>=PRISM_MESH_WORD(2u))return diffuseOnly(ny,toLight,vec3(1),materialRoughness(0xffffffffu));
    uint id=PRISM_MESH_WORD(meshTriangle(triangle)+15u);
    if(!hasPbr(id))return diffuseOnly(ny,toLight,vec3(1),materialRoughness(id));
    Hit h=Hit(vec3(0),ny,prismSampleNativeMaterial(id,uv),id,triangle,uv,ny,vec2(0));
    return surfaceBsdf(h,-toLight,RayCone(0.,0.));
}
float photonDensity(CameraLink link,vec3 toLight){
    SurfaceBsdf b=photonProposal(link.triangle,link.uv,link.receiver.n,toLight);
    return bsdfPdf(b,link.receiver.wo)*link.projection;
}

// Split the light paths between finite emitters and the visible hemisphere.
// Each draw from the sky uses the dome CDF without receiver-specific portals.
float localLightProbability(){
    if(PRISM_EMITTER_WORD(3u)==0u)return 0.;
    if(camera.skyScale<=0.)return 1.;
#ifndef PRISM_SKY
    if(!any(greaterThan(diskProbabilities(),vec2(0))))return 1.;
#endif
    return .5;
}
float diskLaunchProbability(){
#ifdef PRISM_SKY
    return any(greaterThan(diskProbabilities(),vec2(0)))?.5:0.;
#else
    return 1.;
#endif
}
const float LAUNCH_RADIUS=64.;
const float LAUNCH_AREA_PDF=invPi/(LAUNCH_RADIUS*LAUNCH_RADIUS);
const uint DISTANT_VERTEX=0x80000000u,DISK_VERTEX=0x40000000u;

// Camera NEE and BSDF samples already share a power heuristic. Return
// their combined share and the individual VC and VM shares of the path.
vec3 splitWeights(vec2 cameraDensities,float connections,float scatter){
    float merges=connections*(float(VCM_PATHS)*mergeArea())*scatter;
    vec4 densities=vec4(cameraDensities,connections,merges);
    float scale=max(max(densities.x,densities.y),max(densities.z,densities.w));
    if(scale<=0.)return vec3(1,0,0);
    densities/=scale;
    densities*=densities;
    return vec3(densities.x+densities.y,densities.zw)/dot(densities,vec4(1));
}

// Local emitters use area measure at both Y and L.
vec3 connectionWeights(CameraLink link,vec3 y,vec3 ny,vec3 light,vec3 nl,uint triangle,vec2 uv,bool continuation){
    vec3 offset=light-y;
    float d2=dot(offset,offset);
    if(d2<1.e-12)return vec3(1,0,0);
    vec3 wi=offset*inversesqrt(d2);
    float scatter=photonDensity(link,wi);
    float projectedLight=max(0.,-dot(nl,wi))/d2;
    float lightPdf=lightAreaPdf(triangle,uv,light,camera.eyeFov.xyz,vec3(0));
    float connections=localLightProbability()*lightPdf*max(0.,dot(ny,wi))*invPi*projectedLight;
    vec2 cameraDensities=link.areaPdf*vec2(lightAreaPdf(triangle,uv,light,y,ny),
        continuation?bsdfPdf(link.receiver,wi)*projectedLight:0.);
    return splitWeights(cameraDensities,connections,scatter);
}

// Directional paths use area at Y and solid angle at infinity. The two
// estimators use the same normalized mixture over the sun and lit moon.
// Its density cancels from the ratio of the camera and light strategies.
// Outside the launch sphere only camera strategies have support.
vec3 skyConnectionWeights(CameraLink link,vec3 y,vec3 ny,vec3 wi,bool fromDisk,int eyeDepth){
    vec3 offset=y-camera.eyeFov.xyz;
    if(dot(offset,offset)>LAUNCH_RADIUS*LAUNCH_RADIUS || wi.y<=0.)return vec3(1,0,0);
    float direct=fromDisk?1.:environmentPdf(y,wi);
    float emitted=fromDisk?diskLaunchProbability():(1.-diskLaunchProbability())*skyDomePdf(wi);
    float connections=(1.-localLightProbability())*emitted*LAUNCH_AREA_PDF*max(0.,dot(ny,wi));
    float bsdf=eyeDepth==PRISM_MAX_BOUNCES?0.:bsdfPdf(link.receiver,wi);
    if(fromDisk)bsdf=diskRelativePdf(wi,bsdf);
    float scatter=photonDensity(link,wi);
    return splitWeights(link.areaPdf*vec2(direct,bsdf),connections,scatter);
}

vec3 photoDistant(PathWeight throughput,vec3 p,SurfaceBsdf b,CameraLink link,int depth,bool fromDisk,uint rng){
    float pdf=1.;
    vec3 outside=fromDisk?sampleCelestialDisk(rng):sampleEnvironment(p,rng,pdf);
    if(pdf<=0. || outside.y<=0.)return vec3(0);
    if(dot(outside,b.n)<=0. && material[glassTable()]==0u)return vec3(0);
    bool refracted;
    vec3 wi;
    float pmf;
    uvec2 planes=proposeConnection(p,p+outside*sceneRayLimit(p),true,material[glassTable()],rng,pmf);
    refracted=planes.x!=0u;
    vec3 incident=evaluateDistant(throughput,p,outside,fromDisk,planes,wi);
    float weight=1./pmf;
    if(!refracted){
        if(link.areaPdf>0.)weight*=skyConnectionWeights(link,p,b.n,wi,fromDisk,depth).x;
        float density=bsdfPdf(b,wi);
        if(depth<PRISM_MAX_BOUNCES)weight*=prismEmitterPowerWeight(pdf,fromDisk?diskRelativePdf(outside,density):density);
    }
    return illuminate(throughput,b,wi,incident)*(weight/pdf);
}

vec3 photoDirect(PathWeight throughput,vec3 p,SurfaceBsdf b,CameraLink link,vec3 draws,uint rng,bool continuation){
    EmitterPoint l;
    if(!sampleEmitter(p,b.n,draws,l))return vec3(0);
    float cameraShare=connectionWeights(link,p,b.n,l.p,l.normal,l.triangle,l.uv,continuation).x;
    // A solved glass pair is outside the ordinary diffuse VC/VM partition.
    return estimateEmitter(throughput,p,b,l,hash(rng^0x1fa29b35u),continuation,cameraShare);
}

#ifdef PASS_VCM_LIGHT
bool launchDistant(inout uint rng,uint at,float pmf,out Hit y,out vec3 toLight,out vec3 flux){
    if(camera.skyScale<=0.)return false;
    float diskPmf=diskLaunchProbability();
    bool fromDisk=sample01(rng)<diskPmf;
    if(fromDisk){
        toLight=sampleCelestialDisk(rng);
        pmf*=diskPmf;
    }else{
        float u=sample01(rng),v=sample01(rng);
        toLight=sampleSkyDome(u,v,rng);
        pmf*=(1.-diskPmf)*skyDomePdf(toLight);
    }
    if(pmf<=0. || toLight.y<=0.)return false;
    // Parallel rays start on a disk perpendicular to the sampled direction.
    // A reciprocal visibility query at Y includes occluders outside the disk.
    float r=LAUNCH_RADIUS*sqrt(sample01(rng)),phi=twoPi*sample01(rng);
    vec3 origin=camera.eyeFov.xyz+LAUNCH_RADIUS*toLight+tangentFrame(toLight)*(r*vec2(cos(phi),sin(phi)));
    if(!trace(origin,-toLight,2.*LAUNCH_RADIUS,y) || opticalBoundary(y))return false;
    vec3 p=surfaceOrigin(y);
    if(distance(p,camera.eyeFov.xyz)>LAUNCH_RADIUS || dot(y.normal,toLight)<=0.)return false;
    vec3 wi;
    flux=evaluateDistant(p,toLight,fromDisk,uvec2(0),wi);
    if(!any(greaterThan(flux,vec3(0))))return false;
    // Keep the inverse density separate from the RGB spectrum.
    lightPaths[at+27u]=floatBitsToUint(1./(pmf*LAUNCH_AREA_PDF));
    // Reuse the triangle ID and barycentric words. Positive unit Y fits in
    // the low 30 bits, and a PBM1 triangle ID cannot reach bit 31.
    lightPaths[at]=DISTANT_VERTEX|(fromDisk?DISK_VERTEX:0u)|floatBitsToUint(toLight.y);
    lightPaths[at+14u]=floatBitsToUint(toLight.x);
    lightPaths[at+15u]=floatBitsToUint(toLight.z);
    return true;
}

bool launchLocal(inout uint rng,uint at,float pmf,out Hit y,out vec3 toLight,out vec3 flux){
    EmitterPoint light;
    float a=sample01(rng),b=sample01(rng),c=sample01(rng);
    if(!sampleEmitter(camera.eyeFov.xyz,vec3(0),vec3(a,b,c),light))return false;
    vec3 origin=offsetPlane(light.p,light.normal,1.);
    float u=sample01(rng),v=sample01(rng);
    vec3 d=cosineRay(light.normal,vec2(u,v));
    if(!trace(origin,d,sceneRayLimit(origin),y) || opticalBoundary(y))return false;
#ifdef PRISM_MEDIA
    if(mediaAt(origin).x!=0u)return false;
#endif
    float lengthLY=distance(origin,y.point);
    if(crossesGlass(origin,d,lengthLY))return false;
    // The Lambertian launch PDF cancels the emitter cosine.
    toLight=-d;
    flux=light.radiance;
    lightPaths[at+27u]=floatBitsToUint(airTransmittance(origin,d,lengthLY)/(pmf*invPi*light.areaPdf));
    lightPaths[at]=light.triangle+1u;
    lightPaths[at+14u]=floatBitsToUint(light.bary.x);
    lightPaths[at+15u]=floatBitsToUint(light.bary.y);
    return true;
}

void traceLightPath(){
    uint id=gl_WorkGroupID.x*64u+gl_LocalInvocationIndex;
    if(id>=VCM_PATHS)return;
    uint at=lightVertex(id);
    lightPaths[at]=0u;
    lightPaths[at+25u]=0u;
    uint rng=hash(id^hash(camera.seed*0xb209a79bu));
    Hit y;
    vec3 toLight,flux;
    float localPmf=localLightProbability();
    if(sample01(rng)<localPmf){
        if(!launchLocal(rng,at,localPmf,y,toLight,flux))return;
    }else if(!launchDistant(rng,at,1.-localPmf,y,toLight,flux))return;

    SurfaceBsdf materialY=photonProposal(y.triangle,y.uv,y.normal,toLight);
    vec3 p=surfaceOrigin(y);
    storeLightVector(at+1u,p);
    storeLightVector(at+4u,y.normal);
    // The camera determines the footprint at Y. Preserve its primitive and
    // UV so VC and VM can filter it with the same cone as a continuation.
    lightPaths[at+7u]=y.triangle;
    lightPaths[at+8u]=floatBitsToUint(y.id==0xffffffffu?y.bary.x:y.uv.x);
    lightPaths[at+9u]=floatBitsToUint(y.uv.y);
    storeLightVector(at+11u,flux);

    float u=sample01(rng),v=sample01(rng);
    vec3 next=sampleBsdf(materialY,vec2(u,v));
    float pdf=bsdfPdf(materialY,next);
    if(pdf<=0.)return;
    lightPaths[at+10u]=floatBitsToUint(pdf);
    Hit x;
    if(!trace(p,next,sceneRayLimit(p),x) || opticalBoundary(x))return;
    float extent=distance(p,x.point);
    vec3 planet;
    aerialPerspective(p,next,extent,planet);
    // Delay both BSDF factors until the camera path supplies its wavelengths.
    storeLightVector(at+16u,x.point);
    storeLightVector(at+19u,x.normal);
    storeLightVector(at+22u,planet*airTransmittance(p,next,extent));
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

SurfaceBsdf vertexBsdf(uint triangle,vec2 uv,vec3 y,vec3 ny,vec3 wi,RayCone cone,float extent){
    if(triangle>=PRISM_MESH_WORD(2u))
        return diffuseOnly(ny,-wi,farAlbedo(uv.x)*.86,materialRoughness(0xffffffffu));
    uint id=PRISM_MESH_WORD(meshTriangle(triangle)+15u);
    Hit h=Hit(y,ny,prismSampleNativeMaterial(id,uv),id,triangle,uv,ny,vec2(0));
    advanceCone(cone,extent);
    return surfaceBsdf(h,wi,cone);
}

vec3 vertexEstimate(PathWeight w,RayCone cone,uint at,vec3 x,SurfaceBsdf bx,int depth,bool merge){
    uint source=lightPaths[at];
    bool distant=(source&DISTANT_VERTEX)!=0u;
    if(source==0u)return vec3(0);
    vec3 y=lightVector(at+1u),ny=lightVector(at+4u);
    vec3 delta=y-x;
    float d2=dot(delta,delta);
    if(d2<1.e-8)return vec3(0);
    vec3 wi=delta*inversesqrt(d2);
    if(dot(wi,bx.n)<=0. || dot(wi,ny)>=0.)return vec3(0);
    float extent=sqrt(d2);
    if(!merge && traceOccluded(x,wi,0.,extent,cameraRay))return vec3(0);
    uint primitive=lightPaths[at+7u];
    vec2 chart=uintBitsToFloat(uvec2(lightPaths[at+8u],lightPaths[at+9u]));
    scatterCone(cone,bx,wi);
    SurfaceBsdf by=vertexBsdf(primitive,chart,y,ny,wi,cone,extent);
    CameraLink link=eyeLink(bsdfPdf(bx,wi),d2,bx.n,by,primitive,chart);
    vec2 parameters=uintBitsToFloat(uvec2(lightPaths[at+14u],lightPaths[at+15u]));
    vec3 toLight,shares;
    if(distant){
        toLight=vec3(parameters.x,uintBitsToFloat(source&0x3fffffffu),parameters.y);
        shares=skyConnectionWeights(link,y,ny,toLight,(source&DISK_VERTEX)!=0u,depth+1);
    }else{
        uint triangle=source-1u,record=meshTriangle(triangle);
        vec3 light=trianglePoint(triangle,parameters),a=prismReadMeshVec3(record);
        vec3 nl=normalize(cross(prismReadMeshVec3(record+3u)-a,prismReadMeshVec3(record+6u)-a));
        vec2 uv=prismReadMeshVec2(record+9u);
        uv+=uvEdges(record,uv)*parameters;
        shares=connectionWeights(link,y,ny,light,nl,triangle,uv,depth+1<PRISM_MAX_BOUNCES);
        toLight=normalize(light-y);
    }
    // Evaluate Y in radiance order even for a light-side sample. Convert
    // the launch's geometric projection to the projection toward X.
    float incidentCosine=dot(ny,toLight);
    if(incidentCosine<=0.)return vec3(0);
    float scale=uintBitsToFloat(lightPaths[at+27u])/incidentCosine;
    if(merge){
        vec3 d=normalize(y-lightVector(at+16u));
        float pdf=uintBitsToFloat(lightPaths[at+10u]),cosine=dot(bx.n,d);
        if(pdf<=0. || cosine<=0. || dot(ny,-d)<=0.)return vec3(0);
        by.wo=-d;
        scatterWeight(w,bx,d);
        scatterWeight(w,by,toLight);
        attenuate(w,lightVector(at+22u));
        return contribution(w,lightVector(at+11u))*(scale*dot(ny,-d)*shares.z/(cosine*pdf));
    }
    // Match the capture's ordinary continuation policy on X -> Y.
    // Smooth glass connections to L stay in the explicit manifold estimator.
    vec3 planet;
    aerialPerspective(x,wi,extent,planet);
    scatterWeight(w,bx,wi);
    scatterWeight(w,by,toLight);
    attenuate(w,planet);
    return contribution(w,lightVector(at+11u))*(scale*dot(ny,-wi)*airTransmittance(x,wi,extent)*shares.y/d2);
}

vec3 connectAndMerge(PathWeight w,RayCone cone,Hit hit,SurfaceBsdf b,int depth,uint stream){
    if(depth>=PRISM_MAX_BOUNCES || (PRISM_EMITTER_WORD(3u)==0u && camera.skyScale<=0.))return vec3(0);
    uint path=hash(stream^0xa0e2841u)&(VCM_PATHS-1u);
    vec3 p=surfaceOrigin(hit);
    vec3 connect=vertexEstimate(w,cone,lightVertex(path),p,b,depth,false);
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
            merge+=stepSize*vertexEstimate(w,cone,at,p,b,depth,true);
        }
    }
    return connect+merge/(mergeArea()*float(VCM_PATHS));
}
