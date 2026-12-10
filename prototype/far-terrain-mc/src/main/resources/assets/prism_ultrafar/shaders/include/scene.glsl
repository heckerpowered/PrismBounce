// All ray positions are relative to the coarse field in XZ and use world block Y.
struct SceneHit {
    float t;
    vec3 normal;
    vec4 texel;
    uint state;
    bool authoritative;
};

bool inSurface(ivec2 c) {
    return surfaceOrigin.w != 0. && all(greaterThanEqual(c,ivec2(0))) &&
           all(lessThan(c,surfaceSize.xz)) && surfaceValid(c);
}

float faceExit(vec2 p,vec2 d,ivec2 cell,float pitch) {
    return min(farNext(p.x,d.x,cell.x,1,pitch),farNext(p.y,d.y,cell.y,1,pitch));
}

bool shapeEntry(vec3 p,vec3 d,float height,out float at,out vec3 normal) {
    float en=-1.e30,ex=1.e30;
    int axis=0;
    for(int i=0;i<3;i++){
        float extent=i==1?height:1.;
        if(d[i]==0.) {if(p[i]<0. || p[i]>=extent)return false;continue;}
        float a=-p[i]/d[i], b=(extent-p[i])/d[i];
        float nearFace=min(a,b);
        if(nearFace>en){en=nearFace;axis=i;}
        ex=min(ex,max(a,b));
    }
    at=en;normal=vec3(0);normal[axis]=d[axis]>0.?-1.:1.;
    return en<ex;
}

bool blockFace(vec3 eye,vec3 d,ivec3 cell,uint state,float lo,float hi,float cone,
               bool checkOwner,out SceneHit hit) {
    vec3 base=eye-vec3(cell);float t;vec3 n;
    uint flags=surfaceFlags(state);
    for(int plane=0;plane<2;plane++){
        if((flags&8u)!=0u){
            float signZ=plane==0?-1.:1.;
            float den=d.x+signZ*d.z;
            if(abs(den)<1.e-8)continue;
            t=((plane==0?0.:1.)-base.x-signZ*base.z)/den;
            n=normalize(vec3(1.,0.,signZ))*(den>0.?-1.:1.);
            vec3 pt=base+d*t;
            if(pt.x<.05||pt.x>.95||pt.y<0.||pt.y>1.)continue;
        }else{
            if(plane!=0 || !shapeEntry(base,d,surfaceBlockHeight(state,cell),t,n))break;
        }
        // Clip traversal intervals, never manufacture a face at an ownership or LOD cut.
        if(t<lo-.00006 || t>=hi || t<0.)continue;
        if(checkOwner && farVanillaOwns(surfaceOrigin.xyz+vec3(cell)+.5))return false;
        vec3 uvw=clamp(base+t*d,0.,1.);
        if((flags&8u)==0u) {
            ivec3 neighbor=cell+ivec3(n);
            uint other=surfaceState(neighbor);
            if((flags&2u)!=0u && (surfaceFlags(other)&2u)!=0u)continue;
            if(other!=0u && (surfaceFlags(other)&(1u|2u|8u))==0u){
                float h=surfaceBlockHeight(other,neighbor);
                if((n.y<-.5 && h>=1.) || (n.y>.5 && uvw.y>=1. && h>0.) ||
                   (n.y==0. && uvw.y<h))continue;
            }
        }
        float lod=log2(max(1.,16.*cone*max(t,0.)));
        vec4 texel=surfaceTexel(state,cell.xz,uvw,n,lod);
        if(texel.a<.5 && (flags&2u)==0u)continue;
        if(texel.a<=0.)continue;
        if((flags&8u)!=0u && plane==0) {
            // The second diagonal can be closer. Its alpha test is independent.
            float den=d.x+d.z;
            if(abs(den)>1.e-8){
                float t2=(1.-base.x-base.z)/den;
                vec3 p2=base+t2*d;
                if(t2>=lo && t2<t && p2.x>=.05 && p2.x<=.95 && p2.y>=0. && p2.y<=1.){
                    vec3 n2=normalize(vec3(1.,0.,1.))*(den>0.?-1.:1.);
                    vec4 c2=surfaceTexel(state,cell.xz,p2,n2,lod);
                    if(c2.a>=.5){hit=SceneHit(t2,n2,c2,state,true);return true;}
                }
            }
        }
        hit=SceneHit(t,n,texel,state,true);return true;
    }
    return false;
}

bool detailedTrace(vec3 origin,vec3 d,float lo,float hi,float cone,bool checkOwner,out SceneHit hit) {
    vec3 o=origin-surfaceOrigin.xyz;
    float enter=lo,leave=hi;
    if(!farSlab(o.x,d.x,0.,float(surfaceSize.x),enter,leave) ||
       !farSlab(o.z,d.z,0.,float(surfaceSize.z),enter,leave) ||
       !farSlab(o.y,d.y,0.,float(surfaceSize.y),enter,leave))return false;
    ivec2 cell=clamp(ivec2(farCell(o.x+d.x*enter,d.x,1.),farCell(o.z+d.z*enter,d.z,1.)),
                     ivec2(0),surfaceSize.xz-1);
    float t=enter;
    for(int step=0;step<=surfaceSize.x+surfaceSize.z && t<leave;step++){
        ivec2 group=cell/8;
        vec2 groupEdge=vec2(farNext(o.x,d.x,group.x*8,8,1.),farNext(o.z,d.z,group.y*8,8,1.));
        float groupEnd=min(leave,min(groupEdge.x,groupEdge.y));
        vec2 groupY=o.y+d.y*vec2(t,groupEnd);
        int groupLo,groupHi;
        if(!surfaceGroupBounds(group,groupLo,groupHi) || min(groupY.x,groupY.y)>float(groupHi) ||
           max(groupY.x,groupY.y)<float(groupLo)){
            if(groupEnd>=leave)break;
            ivec2 side=ivec2(floor(o.xz+groupEnd*d.xz));
            cell.x=groupEdge.x<=groupEdge.y?group.x*8+(d.x>0.?8:-1):clamp(side.x,8*group.x,8*group.x+7);
            cell.y=groupEdge.y<=groupEdge.x?group.y*8+(d.z>0.?8:-1):clamp(side.y,8*group.y,8*group.y+7);
            if(any(lessThan(cell,ivec2(0)))||any(greaterThanEqual(cell,surfaceSize.xz)))break;
            t=max(groupEnd,t);
            continue;
        }
        vec2 edge=vec2(farNext(o.x,d.x,cell.x,1,1.),farNext(o.z,d.z,cell.y,1,1.));
        float end=min(leave,min(edge.x,edge.y));
        int lowY,highY;
        if(end>t && surfaceBounds(cell,lowY,highY)){
            float a=t,b=end;
            if(farSlab(o.y,d.y,float(lowY),float(highY),a,b)){
                int y0=clamp(farCell(o.y+d.y*a,d.y,1.),lowY,highY-1);
                int y1=clamp(int(floor(o.y+d.y*b)),lowY,highY-1);
                for(int j=0;j<=abs(y1-y0);j++){
                    ivec3 pos=ivec3(cell.x,y0+(d.y<0.?-j:j),cell.y);
                    uint state=surfaceState(pos);
                    if(state!=0u && blockFace(o,d,pos,state,t,end,cone,checkOwner,hit))return true;
                }
            }
        }
        if(end>=leave)break;
        if(edge.x<=edge.y)cell.x+=d.x>0.?1:-1;
        if(edge.y<=edge.x)cell.y+=d.z>0.?1:-1;
        if(any(lessThan(cell,ivec2(0)))||any(greaterThanEqual(cell,surfaceSize.xz)))break;
        t=max(end,t);
    }
    return false;
}

bool coarseOccupied(vec3 p){
    ivec2 col=ivec2(floor(p.xz/eyePitch.w));int y=int(floor(p.y))+64;
    if(any(lessThan(col,ivec2(0))) || any(greaterThanEqual(col,ivec2(grid.x))) || y<0 || y>=384)return false;
    uint bits=FAR_WORD(grid.y+12*(col.y*grid.x+col.x)+(y>>5));
    return (bits & (1u<<uint(y&31)))!=0u;
}

bool middleCovers(vec2 p){
    if(landBase.w==0.)return false;
    vec2 land=(p-landBase.xy)/landBase.z;
    if(any(lessThan(land,vec2(0))) || any(greaterThanEqual(land,vec2(landGrid.xy))))return false;
    if(landGrid.z!=0)return true;
    ivec2 cell=ivec2(floor(land-.5));
    int records=int(texelFetch(FarLandscape,11).r);
    for(int k=0;k<4;k++){
        ivec2 c=clamp(cell+ivec2(k&1,k>>1),ivec2(0),landGrid.xy-1);
        if((texelFetch(FarLandscape,records+4*(c.y*landGrid.x+c.x)+3).r>>31u)==0u)return false;
    }
    return true;
}

bool coarseTrace(vec3 o,vec3 d,float lo,float hi,float cone,bool checkOwner,out SceneHit hit){
    float t=lo;
    // Each rejection advances beyond an ownership section, a detailed column or a coarse voxel.
    while(t<hi){
        FarHit f;
        if(!farTrace(o,d,t,hi,grid.x,eyePitch.w,grid.y,grid.z!=0,f))return false;
        vec3 p=o+f.t*d;
        vec3 inside=p-f.normal*.01;
        ivec2 sub=ivec2(floor(inside.xz-surfaceOrigin.xz));
        float skip=0.;
        vec2 land=(inside.xz-landBase.xy)/max(landBase.z,1.);
        ivec2 landCell=ivec2(floor(land-.5));
        if(inSurface(sub)){
            skip=faceExit(p.xz-surfaceOrigin.xz,d.xz,sub,1.);
        }else if(middleCovers(inside.xz)){
            skip=faceExit(p.xz-landBase.xy-.5*landBase.z,d.xz,landCell,landBase.z);
        }else if(checkOwner && farVanillaOwns(inside)){
            skip=farOwnedExit(p,d);
        }else if(f.t==t && t>0. && coarseOccupied(p-d*.02)){
            ivec2 c=ivec2(farCell(p.x,d.x,eyePitch.w),farCell(p.z,d.z,eyePitch.w));
            int y=farCell(p.y,d.y,1.);
            skip=min(faceExit(p.xz,d.xz,c,eyePitch.w),farNext(p.y,d.y,y,1,1.));
        }else{
            float lod=log2(max(1.,16.*cone*f.t));
            hit=SceneHit(f.t,f.normal,surfaceFallback(fract(inside),f.normal,lod),0u,false);return true;
        }
        // Always move by at least one positive float ULP in this ray's parameter.
        float next=max(t,f.t+max(skip,0.));
        t=uintBitsToFloat(floatBitsToUint(next)+1u);
    }
    return false;
}

#include <prism_ultrafar:landscape.glsl>
// Split the ray at the four XZ boundaries. At each interval, complete finer data
// owns even empty space, while partial data competes for the closest actual face.
bool sceneTrace(vec3 o,vec3 d,float lo,float hi,float cone,bool checkOwner,out SceneHit hit){
    if(checkOwner)lo=farOwnedStart(o,d,lo,hi);
    if(lo>=hi)return false;
    float nearA=lo,nearB=hi,midA=lo,midB=hi;
    bool nearBox=surfaceOrigin.w!=0. &&
        farSlab(o.x-surfaceOrigin.x,d.x,0.,float(surfaceSize.x),nearA,nearB) &&
        farSlab(o.z-surfaceOrigin.z,d.z,0.,float(surfaceSize.z),nearA,nearB);
    bool midBox=landBase.w!=0. &&
        farSlab(o.x-landBase.x,d.x,0.,float(landGrid.x)*landBase.z,midA,midB) &&
        farSlab(o.z-landBase.y,d.z,0.,float(landGrid.y)*landBase.z,midA,midB);
    float start=lo;
    while(start<hi){
        bool nearHere=nearBox && nearA<=start && start<nearB;
        bool midHere=midBox && midA<=start && start<midB;
        float end=hi;
        if(nearBox && start<nearB)end=min(end,nearHere?nearB:nearA);
        if(midBox && start<midB)end=min(end,midHere?midB:midA);
        bool found=false;
        float closest=end;
        if(nearHere && detailedTrace(o,d,start,closest,cone,checkOwner,hit)){
            found=true;closest=hit.t;
        }
        if(!nearHere || surfaceSize.w==0){
            int levels=landGrid.w>0?2:1;
            for(int level=0;level<levels;level++){
                bool mid=level==0;
                if(mid && !midHere)continue;
                if(!mid && midHere && landGrid.z!=0)break;
                landscapeOffset=mid?0:landGrid.w;
                SceneHit candidate;
                bool wins=landRay(o,d,start,closest,cone,checkOwner,mid?landBase.xy:vec2(0),
                                  mid?landBase.z:eyePitch.w,mid?landGrid.xy:ivec2(grid.x),candidate);
                landscapeOffset=0;
                if(wins){hit=candidate;found=true;closest=candidate.t;}
            }
            SceneHit coarse;
            if(landGrid.w==0 && (!midHere || landGrid.z==0) &&
               coarseTrace(o,d,start,closest,cone,checkOwner,coarse)){
                found=true;hit=coarse;
            }
        }
        if(found)return true;
        start=end;
    }
    return false;
}
