// Disjoint specular partitions. (0,0) is the straight path, (a,0) reflects
// from a single oriented plane, (a,b) transmits through a pane, and two
// packed pairs encode four interfaces in scenes with at most 65535 planes.
bool twoPanes(uint count){
#ifdef PRISM_EXTENDED_GLASS
    return count>=2u && count<=65535u;
#else
    return false;
#endif
}
uint packPane(uvec2 ids){return ids.x|(ids.y<<16u);}
uvec2 unpackPane(uint ids){return uvec2(ids&65535u,ids>>16u);}

struct GlassChain {GlassPair first,second;bool two;};
struct ChainPath {GlassPath first,last;};
bool readChain(uvec2 ids,inout OpticalFilter beam,out GlassChain chain){
    chain.two=twoPanes(material[glassTable()]) && (ids.x>>16u)!=0u;
    if(chain.two){
        return readGlassPair(unpackPane(ids.x),beam,chain.first) &&
               readGlassPair(unpackPane(ids.y),beam,chain.second);
    }
    return readGlassPair(ids,beam,chain.first);
}
bool shootChain(vec3 start,vec3 wi,GlassChain chain,out ChainPath path,out RayDifferential ray){
    ray=RayDifferential(start,wi,mat2x3(0.),tangentFrame(wi));
    if(!transmitPane(ray,chain.first,path.first))return false;
    if(chain.two)return transmitPane(ray,chain.second,path.last);
    path.last=path.first;
    return true;
}

bool visibleChain(vec3 start,GlassChain chain,ChainPath path,float lastDistance,inout OpticalFilter beam){
    if(!chain.two)return visibleGlassPath(start,chain.first,path.first,lastDistance,beam);
    // The second entry check also tests the entire air gap. Do not subtract
    // either gap a second time in the first pane's terminal visibility ray.
    return visibleGlassPath(start,chain.first,path.first,0.,beam) &&
           visibleGlassPath(path.first.exitPoint,chain.second,path.last,lastDistance,beam);
}

bool mirrorSegment(vec3 start,vec3 wi,uint id,float limit,out vec3 bounce,out vec3 wo,inout OpticalFilter beam){
    vec3 point,n;
    uint optics;
    readGlassPlane(id,point,n,optics);
    float cosine=-dot(wi,n);
    if(cosine<=1.e-6)return false;
    float distanceToPlane=dot(start-point,n)/cosine;
    if(distanceToPlane<=connectionEpsilon || distanceToPlane>=limit)return false;
    if(!reachesInterface(start,wi,distanceToPlane,n,id))return false;
    bounce=start+distanceToPlane*wi;
    wo=reflect(wi,n);
    float ior=planeIor(id,optics,beam);
    float cosInside=sqrt(max(0.,1.-(1.-cosine*cosine)/(ior*ior)));
    float fresnel=1.-interfaceTransmission(1.,ior,cosine,cosInside);
    if(fresnel<=0.)return false;
    beam.gain*=fresnel;
    beam.pdfScale/=fresnel;
    return true;
}
bool mirrorEmitter(vec3 start,vec3 end,vec3 nl,uint id,out vec3 wi,inout OpticalFilter beam){
    vec3 point,n;
    uint optics;
    readGlassPlane(id,point,n,optics);
    float height=dot(end-point,n);
    if(height<=connectionEpsilon)return false;
    vec3 virtualLight=end-2.*height*n;
    float lengthSquared=dot(virtualLight-start,virtualLight-start);
    if(lengthSquared<1.e-12)return false;
    wi=(virtualLight-start)*inversesqrt(lengthSquared);
    vec3 bounce,wo;
    if(!mirrorSegment(start,wi,id,sqrt(lengthSquared),bounce,wo,beam))return false;
    float cosLight=dot(nl,-wo),lastDistance=distance(bounce,end);
    if(cosLight<=0. || !openFogSegment(bounce,wo,lastDistance))return false;
    filterAir(beam,start,wi,distance(start,bounce));
    filterAir(beam,bounce,wo,lastDistance);
    beam.gain*=cosLight/lengthSquared;
    beam.pdfScale*=lengthSquared/cosLight;
    return true;
}

// Fixed-endpoint manifold next event estimation. Newton updates the incident
// direction in its tangent space. Differentiate through every refraction
// before projecting onto the plane at the target.
bool connectSpecularEmitter(vec3 start,vec3 end,vec3 lightNormal,uvec2 ids,
                            out vec3 wi,inout OpticalFilter beam){
#ifdef PRISM_EXTENDED_GLASS
    if(ids.y==0u)return mirrorEmitter(start,end,lightNormal,ids.x,wi,beam);
#endif
    GlassChain chain;
    if(!readChain(ids,beam,chain))return false;
    vec3 chord=normalize(end-start);
    wi=chord;
    if(!chain.two && length(chain.first.entryNormal-chain.first.exitNormal)<1.e-6 &&
       !parallelSlabDirection(start,end,chain.first,wi))return false;
    mat2x3 basis=tangentFrame(chord);
    float tolerance=connectionEpsilon+1.e-6*distance(start,end);
    for(int i=0;i<12;i++){
        RayDifferential ray;
        ChainPath path;
        if(!shootChain(start,wi,chain,path,ray) || !intersectPlane(ray,end,chord))return false;
        vec2 residual=transpose(basis)*(ray.p-end);
        if(length(residual)<=tolerance){
            float projectedArea=abs(dot(cross(ray.dp[0],ray.dp[1]),path.last.wo));
            float cosLight=dot(lightNormal,-path.last.wo);
            if(projectedArea<=1.e-12 || cosLight<=0.)return false;
            float lastDistance=distance(path.last.exitPoint,end);
            if(!visibleChain(start,chain,path,lastDistance,beam))return false;
            filterAir(beam,path.last.exitPoint,path.last.wo,lastDistance);
            beam.gain*=cosLight/projectedArea;
            beam.pdfScale*=projectedArea/cosLight;
            return true;
        }
        mat2 jacobian=transpose(basis)*ray.dp;
        if(abs(determinant(jacobian))<1.e-12)return false;
        vec3 correction=tangentFrame(wi)*(inverse(jacobian)*residual);
        bool improved=false;
        for(int backtrack=0;backtrack<6;backtrack++){
            vec3 next=normalize(wi-correction);
            ChainPath trial;
            RayDifferential candidate;
            if(shootChain(start,next,chain,trial,candidate) && intersectPlane(candidate,end,chord)
                && distance(candidate.p,end)<length(residual)){wi=next;improved=true;break;}
            correction*=.5;
        }
        if(!improved)return false;
    }
    return false;
}

float sceneRayLimit(vec3 p);
bool inversePaneDirection(vec3 outside,GlassPair pane,out vec3 insideDirection){
    if(dot(outside,pane.exitNormal)<=0.)return false;
    float ior=pane.ior;
    vec3 reverseInside=refract(-outside,pane.exitNormal,1./ior);
    if(dot(reverseInside,reverseInside)<.5 || dot(reverseInside,pane.entryNormal)>=0.)return false;
    insideDirection=-refract(reverseInside,pane.entryNormal,ior);
    return dot(insideDirection,insideDirection)>.5;
}
bool connectSpecularSky(vec3 p,vec3 outside,uvec2 ids,out vec3 wi,out vec3 exitPoint,inout OpticalFilter beam){
#ifdef PRISM_EXTENDED_GLASS
    if(ids.y==0u){
        vec3 point,n,wo;
        uint optics;
        readGlassPlane(ids.x,point,n,optics);
        wi=reflect(outside,n);
        if(!mirrorSegment(p,wi,ids.x,sceneRayLimit(p),exitPoint,wo,beam) ||
           !openFogSegment(exitPoint,wo,sceneRayLimit(exitPoint)))return false;
        float lengthToMirror=distance(exitPoint,p);
        filterAir(beam,p,wi,lengthToMirror);
#ifndef PRISM_VOLUME_WALK
        beam.gain*=cloudTransmittance(p,wi,lengthToMirror);
#endif
        return true;
    }
#endif
    GlassChain chain;
    if(!readChain(ids,beam,chain))return false;
    vec3 air=outside;
    if(chain.two && !inversePaneDirection(outside,chain.second,air))return false;
    if(!inversePaneDirection(air,chain.first,wi))return false;
    ChainPath path;
    RayDifferential ray;
    if(!shootChain(p,wi,chain,path,ray) || dot(path.last.wo,outside)<.99999 ||
       !visibleChain(p,chain,path,sceneRayLimit(path.last.exitPoint),beam))return false;
    float determinantOmega=abs(dot(cross(ray.dd[0],ray.dd[1]),ray.d));
    if(determinantOmega<=1.e-9)return false;
    beam.gain/=determinantOmega;
    beam.pdfScale*=determinantOmega;
#ifndef PRISM_VOLUME_WALK
    beam.gain*=cloudTransmittance(p,wi,distance(p,path.first.entry));
    if(chain.two){
        vec3 q=path.first.exitPoint;
        beam.gain*=cloudTransmittance(q,path.first.wo,distance(q,path.last.entry));
    }
#endif
    exitPoint=path.last.exitPoint;
    return true;
}
