// PFS1, uint32 words in an R32_UINT texel buffer. Positions passed to surfaceState
// and surfaceBounds are relative to the dataset origin; normal points out of the block.
ivec3 surfaceFileOrigin(){return ivec3(SURFACE_WORD(4),SURFACE_WORD(5),SURFACE_WORD(6));}
ivec3 surfaceFileSize(){return ivec3(SURFACE_WORD(7),SURFACE_WORD(8),SURFACE_WORD(9));}
int surfaceColumn(ivec2 xz){
    ivec2 size=surfaceFileSize().xz;
    return any(lessThan(xz,ivec2(0))) || any(greaterThanEqual(xz,size)) ? -1 : xz.y*size.x+xz.x;
}
uint surfaceColumnRange(int col){
    if(col<0)return 0u;
    ivec2 size=surfaceFileSize().xz;
    return SURFACE_WORD(int(SURFACE_WORD(12))+size.x*size.y+1+col);
}
bool surfaceValid(ivec2 xz){return (surfaceColumnRange(surfaceColumn(xz))>>31u)!=0u;}
bool surfaceBounds(ivec2 xz,out int low,out int high){
    uint range=surfaceColumnRange(surfaceColumn(xz));
    low=int(range&65535u);high=int((range>>16u)&32767u);
    return high>low;
}
bool surfaceGroupBounds(ivec2 group,out int low,out int high){
    ivec2 groups=(surfaceFileSize().xz+7)/8;
    low=0;high=0;
    if(any(lessThan(group,ivec2(0))) || any(greaterThanEqual(group,groups)))return false;
    uint range=SURFACE_WORD(int(SURFACE_WORD(1))+group.y*groups.x+group.x);
    low=int(range&65535u);high=int(range>>16u);
    return high>low;
}
// Returns the state ID and the vertical half-open material interval in this column.
// Includes explicit air between material runs and implicit air below/above them.
uint surfaceRun(ivec3 cell,out int low,out int high){
    int col=surfaceColumn(cell.xz);
    uint bounds=surfaceColumnRange(col);
    int bottom=int(bounds&65535u), top=int((bounds>>16u)&32767u);
    low=0;high=surfaceFileSize().y;
    if(col<0 || bottom==top)return 0u;
    if(cell.y<bottom){high=bottom;return 0u;}
    if(cell.y>=top){low=top;return 0u;}
    int directory=int(SURFACE_WORD(12))+col, runs=int(SURFACE_WORD(13));
    int first=int(SURFACE_WORD(directory)), a=first, b=int(SURFACE_WORD(directory+1));
    while(a<b){
        int mid=a+(b-a)/2;
        if(int(SURFACE_WORD(runs+mid)>>16u)<=cell.y)a=mid+1;
        else b=mid;
    }
    uint record=SURFACE_WORD(runs+a);
    low=a==first?bottom:int(SURFACE_WORD(runs+a-1)>>16u);
    high=int(record>>16u);return record&65535u;
}
uint surfaceState(ivec3 cell){int low,high;return surfaceRun(cell,low,high);}
int surfaceRecord(uint state){return int(SURFACE_WORD(11))+14*int(state);}
uint surfaceFlags(uint state){return SURFACE_WORD(surfaceRecord(state));}
float surfaceHeight(uint state){return uintBitsToFloat(SURFACE_WORD(surfaceRecord(state)+1));}
float surfaceBlockHeight(uint state,ivec3 cell){
    if((surfaceFlags(state)&2u)!=0u && (surfaceFlags(surfaceState(cell+ivec3(0,1,0)))&2u)!=0u)return 1.;
    return surfaceHeight(state);
}
vec3 surfaceLinear(vec3 s){
    return mix(s/12.92,pow((s+.055)/1.055,vec3(2.4)),greaterThan(s,vec3(.04045)));
}
vec3 surfaceTint(uint kind,ivec2 localXZ){
    if(kind==0u)return vec3(1);
    uint rgb=0u;
    if(kind<=3u){
        int col=surfaceColumn(localXZ), n=surfaceFileSize().x*surfaceFileSize().z;
        int id=col<0?0:int(SURFACE_WORD(int(SURFACE_WORD(12))+2*n+1+col));
        rgb=SURFACE_WORD(int(SURFACE_WORD(17))+3*id+int(kind)-1);
    }else if(kind==4u)rgb=0x619961u;
    else if(kind==5u)rgb=0x80a755u;
    else rgb=0x92c648u;
    return surfaceLinear(vec3((rgb>>16u)&255u,(rgb>>8u)&255u,rgb&255u)/255.);
}
vec2 surfaceUV(vec3 p,vec3 n,out int face){
    p=clamp(p,vec3(0),vec3(1));
    if(n.x>.5){face=0;return vec2(1.-p.z,1.-p.y);}
    if(n.x<-.5){face=1;return vec2(p.z,1.-p.y);}
    if(n.y>.5){face=2;return p.xz;}
    if(n.y<-.5){face=3;return vec2(p.x,1.-p.z);}
    if(n.z>.5){face=4;return vec2(p.x,1.-p.y);}
    face=5;return vec2(1.-p.x,1.-p.y);
}
vec4 surfaceMip(int sprite,vec2 uv,int lod){
    int width=16>>lod;
    const int base[5]=int[5](0,256,320,336,340);
    ivec2 pixel=clamp(ivec2(floor(uv*float(width))),ivec2(0),ivec2(width-1));
    uint texel=SURFACE_WORD(int(SURFACE_WORD(14))+341*sprite+base[lod]+pixel.y*width+pixel.x);
    float a=float(texel>>24u)/255.;
    return vec4(a*surfaceLinear(vec3(texel&255u,(texel>>8u)&255u,(texel>>16u)&255u)/255.),a);
}
vec4 surfaceLayer(uint layer,ivec2 xz,vec2 uv,float lod){
    int tile=int(layer&0xffffffu), l=int(floor(lod));
    vec4 c=surfaceMip(tile,uv,l);
    if(l<4 && lod>float(l))c=mix(c,surfaceMip(tile,uv,l+1),fract(lod));
    c.rgb*=surfaceTint(layer>>24u,xz);
    return c;
}
// Straight linear RGB and filtered coverage. The caller applies lighting and handles transmission.
vec4 surfaceTexel(uint state,ivec2 xz,vec3 blockLocal,vec3 normal,float mip){
    int face;vec2 uv=surfaceUV(blockLocal,normal,face);
    if((surfaceFlags(state)&8u)!=0u){
        face=0;
        uv=vec2(clamp((blockLocal.x-.05)/.9,0.,1.),1.-blockLocal.y);
    }
    int at=surfaceRecord(state)+2+2*face;
    float lod=clamp(mip,0.,4.);
    vec4 c=surfaceLayer(SURFACE_WORD(at),xz,uv,lod);
    uint overlay=SURFACE_WORD(at+1);
    if(overlay!=0u)c+=surfaceLayer(overlay,xz,uv,lod);
    return vec4(c.a>0.?c.rgb/c.a:vec3(0),clamp(c.a,0.,1.));
}
vec4 surfaceFallback(vec3 blockLocal,vec3 normal,float mip){
    return surfaceTexel(SURFACE_WORD(16),ivec2(-1),blockLocal,normal,mip);
}
