// Header: signed tile-relative X/Z of the first section, then width and depth.
// Each word following it owns 24 section bits spanning world Y [-64,320).
uniform usamplerBuffer FarOwnership;
bool farVanillaOwns(vec3 p) {
    ivec2 origin=ivec2(texelFetch(FarOwnership,0).r,texelFetch(FarOwnership,1).r);
    ivec2 count=ivec2(texelFetch(FarOwnership,2).r,texelFetch(FarOwnership,3).r);
    ivec2 column=ivec2(floor((p.xz-vec2(origin))/16.));
    int y=int(floor((p.y+64.)/16.));
    if(y<0 || y>=24 || any(lessThan(column,ivec2(0))) || any(greaterThanEqual(column,count)))return false;
    uint bits=texelFetch(FarOwnership,4+column.y*count.x+column.x).r;
    return (bits & (1u<<uint(y)))!=0u;
}
float farSectionEdge(float p,float d) {
    if(d==0.)return 3.4e38;
    float edge=16.*(d>0.?floor(p/16.)+1.:ceil(p/16.)-1.);
    return (edge-p)/d;
}
float farOwnedExit(vec3 p,vec3 d) {
    vec2 origin=vec2(int(texelFetch(FarOwnership,0).r),int(texelFetch(FarOwnership,1).r));
    return min(farSectionEdge(p.x-origin.x,d.x),min(farSectionEdge(p.y,d.y),farSectionEdge(p.z-origin.y,d.z)));
}
// Skip consecutive sections already drawn around the eye before entering any
// terrain data structure. Sparse ownership farther along the ray is checked at hits.
float farOwnedStart(vec3 eye,vec3 d,float start,float end){
    ivec2 size=ivec2(texelFetch(FarOwnership,2).r,texelFetch(FarOwnership,3).r);
    if(size.x==0 || size.y==0)return start;
    vec3 o=eye-vec3(int(texelFetch(FarOwnership,0).r),-64,int(texelFetch(FarOwnership,1).r));
    vec3 p=(o+d*start)/16.;
    ivec3 cell=ivec3(mix(floor(p),ceil(p)-1.,lessThan(d,vec3(0))));
    ivec3 direction=ivec3(sign(d));
    while(start<end && all(greaterThanEqual(cell,ivec3(0))) && all(lessThan(cell,ivec3(size.x,24,size.y)))){
        uint mask=texelFetch(FarOwnership,4+cell.z*size.x+cell.x).r;
        if((mask&(1u<<uint(cell.y)))==0u)break;
        vec3 boundary=16.*vec3(cell+max(direction,ivec3(0)));
        vec3 edges=vec3(3.4e38);
        for(int axis=0;axis<3;axis++)if(direction[axis]!=0)edges[axis]=(boundary[axis]-o[axis])/d[axis];
        float next=min(edges.x,min(edges.y,edges.z));
        cell+=ivec3(lessThanEqual(edges,vec3(next)))*direction;
        start=max(start,next);
    }
    return min(start,end);
}
// Same std140 layout used by the 26.3 fog UBO from the sky pass. The terrain draw-distance
// fade protects the edge of the vanilla mesh, while environmental extinction also affects distant terrain.
layout(std140) uniform Fog {
    vec4 FogColor;
    float FogEnvironmentalStart;
    float FogEnvironmentalEnd;
    float FogRenderDistanceStart;
    float FogRenderDistanceEnd;
    float FogSkyEnd;
    float FogCloudsEnd;
};
vec3 farEnvironmentFog(vec3 color,float distanceToEye) {
    float amount=distanceToEye<=FogEnvironmentalStart?0.:
                 distanceToEye>=FogEnvironmentalEnd?1.:
                 (distanceToEye-FogEnvironmentalStart)/(FogEnvironmentalEnd-FogEnvironmentalStart);
    return mix(color,FogColor.rgb,amount*FogColor.a);
}
