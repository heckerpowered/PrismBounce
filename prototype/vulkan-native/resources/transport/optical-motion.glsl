// A single specular vector represents the stronger Fresnel branch at
// each static interface. The guide uses the reference IOR and never
// changes the random event, wavelength, or throughput of a color path.
const int maxGuideInterfaces=4;
struct GuidePlane {
    vec3 point,normal;
    float eta; // negative for a reflection
    uint triangle;
};
struct GuideChain {
    GuidePlane planes[maxGuideInterfaces];
    int count;
};

#ifndef PRISM_AREA
// Private to one invocation. The first pinhole sample starts at the same
// primary hit. A matched direction therefore implies the same offset ray
// origin. Stop replay permanently at the first Fresnel or dispersion split.
struct GuideHit {
    vec3 direction;
    uint triangle;
    vec2 bary,uv;
};
GuideHit guideHits[2];
int reusableHits=0;

void saveGuideHit(int index,CameraRay ray){
    if(index>=2 || (ray.hit && ray.surface.triangle>=PRISM_MESH_WORD(2u)))return;
    GuideHit cached=GuideHit(ray.direction,0xffffffffu,vec2(0),vec2(0));
    if(ray.hit){
        cached.triangle=ray.surface.triangle;
        cached.bary=ray.surface.bary;
        cached.uv=ray.surface.uv;
    }
    guideHits[index]=cached;
    reusableHits=index+1;
}

bool reuseGuideHit(int index,inout CameraRay ray){
    if(index>=reusableHits)return false;
    GuideHit cached=guideHits[index];
    if(any(notEqual(ray.direction,cached.direction))){
        reusableHits=0;
        return false;
    }
    ray.hit=cached.triangle!=0xffffffffu;
    if(ray.hit)ray.surface=decodeTriangle(cached.triangle,cached.bary,ray.direction,cached.uv);
    return true;
}
#endif

bool shootGuide(GuideChain chain,vec3 direction,bool checkSupport,out RayDifferential ray){
    ray=RayDifferential(camera.prevEyeFov.xyz,direction,mat2x3(0.),tangentFrame(direction));
    for(int i=0;i<chain.count;i++){
        GuidePlane plane=chain.planes[i];
        if(checkSupport){
            // A large view change can switch the dominant lobe, in
            // particular at the critical angle seen from under water.
            float ci=clamp(dot(plane.normal,ray.d),0.,1.);
            float eta=abs(plane.eta);
            float ct=sqrt(max(0.,1.-eta*eta*(1.-ci*ci)));
            bool through=ct>0. && interfaceTransmission(eta,1.,ci,ct)>=.5;
            if(through!=(plane.eta>0.))return false;
            PrismMeshHit hit;
            if(!prismMeshTriangle(plane.triangle,ray.p,ray.d,0.,1.e30,glassBoundaries,hit))return false;
            if(PRISM_MATERIAL_WORD(4u+8u*hit.materialId+3u)==1u &&
               prismAcceptOpaqueOrCutout(hit.materialId,hit.uv,hit.triangle,hit.bary))return false;
        }
        if(!intersectPlane(ray,plane.point,plane.normal))return false;
        if(plane.eta<0.){
            ray.d=reflect(ray.d,plane.normal);
            ray.dd[0]=reflect(ray.dd[0],plane.normal);
            ray.dd[1]=reflect(ray.dd[1],plane.normal);
        }else if(plane.eta!=1. && !transmitAtPlane(ray,plane.normal,plane.eta))return false;
    }
    return true;
}

// Re-aim a ray from the previous eye at the same stationary endpoint.
// Only the two angular coordinates are unknown. Planar reflection and
// Snell differentials propagate the full endpoint Jacobian in one pass.
bool reprojectGuide(GuideChain chain,CameraRay terminal,inout vec3 direction){
    RayDifferential ray;
    // The angular mapping of planar interfaces to infinity is independent
    // of the eye position. The finite supports must still be intersected.
    if(!terminal.hit)return shootGuide(chain,direction,true,ray);
    vec3 target=terminal.surface.point;
    if(chain.count==1 && chain.planes[0].eta<0.){
        GuidePlane plane=chain.planes[0];
        vec3 virtualPoint=plane.point+reflect(target-plane.point,plane.normal);
        direction=normalize(virtualPoint-camera.prevEyeFov.xyz);
        return shootGuide(chain,direction,true,ray);
    }
    mat2x3 basis=tangentFrame(terminal.direction);
    float tolerance=connectionEpsilon+2.e-6*distance(target,camera.prevEyeFov.xyz);
    for(int iteration=0;iteration<5;iteration++){
        if(!shootGuide(chain,direction,false,ray) || !intersectPlane(ray,target,terminal.direction))return false;
        vec2 error=transpose(basis)*(ray.p-target);
        if(dot(error,error)<=tolerance*tolerance)return shootGuide(chain,direction,true,ray);
        mat2 jacobian=transpose(basis)*ray.dp;
        if(abs(determinant(jacobian))<1.e-10)return false;
        vec2 stepAngle=inverse(jacobian)*error;
        if(dot(stepAngle,stepAngle)>.25)return false;
        direction=normalize(direction-tangentFrame(direction)*stepAngle);
    }
    return false;
}

vec3 opticalMotionDirection(CameraRay primary,vec3 fallback,out float albedo){
    albedo=0.;
    CameraRay ray=primary;
    uvec4 layers=cameraLayers(ray.origin);
    if(layers.x==mediumOverflow)return fallback;
    GuideChain chain;
    chain.count=0;
    for(int i=0;i<maxGuideInterfaces;i++){
        Hit h=ray.surface;
        uvec4 after=crossedLayers(layers,ray.origin,ray.direction,distance(ray.origin,h.point),
                                   h.triangle,h.id,h.geometricNormal);
        if(after.x==mediumOverflow)return fallback;
        BoundaryEvent edge=boundaryEvent(ray.direction,h.geometricNormal,layers.x,after.x,-1.);
        if(i==0){
            // For a smooth interface the integrated reflected lobe is
            // the angular Fresnel reflectance, including one at TIR.
            albedo=1.-edge.transmission;
            if(all(equal(primary.origin,camera.prevEyeFov.xyz)))return primary.direction;
        }
        bool transmit=edge.transmission>=.5;
        chain.planes[i]=GuidePlane(h.point,-edge.normal,transmit?edge.eta:-edge.eta,h.triangle);
        chain.count++;
        if(transmit)layers=after;
        h.normal=transmit?-edge.normal:edge.normal;
        ray.origin=surfaceOrigin(h);
        ray.direction=boundaryDirection(edge,ray.direction,transmit);
        ray.hit=trace(ray.origin,ray.direction,sceneRayLimit(ray.origin),ray.surface);
#ifndef PRISM_AREA
        saveGuideHit(i,ray);
#endif
        if(!ray.hit || !opticalBoundary(ray.surface)){
            vec3 direction=primary.direction;
            if(!reprojectGuide(chain,ray,direction) || dot(direction,camera.prevForward)<=0.)return fallback;
            return direction;
        }
    }
    return fallback;
}
