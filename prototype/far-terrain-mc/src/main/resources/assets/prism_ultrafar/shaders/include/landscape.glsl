// The four samples are at the centers of cells. The two triangles meet on x+z=1.
float middleEdge(vec2 worldXZ){
    vec2 p=worldXZ-landBase.xy;
    vec2 margins=min(p,vec2(landGrid.xy)*landBase.z-p);
    return min(margins.x,margins.y);
}
// Fraction of the coarse surface at the exterior edge of the saved landscape.
float edgeBlend(vec2 worldXZ){
    return 1.-smoothstep(0.,min(2.*eyePitch.w,.25*min(landGrid.x,landGrid.y)*landBase.z),middleEdge(worldXZ));
}
// A clamped mid grid has no sample for its exterior half-cell. Continue the
// coarse triangle there so the last row does not acquire a flat vertical lip.
float exteriorHeight(vec2 worldXZ){
    vec2 uv=worldXZ/eyePitch.w-.5,f=fract(uv);
    ivec2 cell=ivec2(floor(uv));
    int records=int(texelFetch(FarLandscape,landGrid.w+11).r);
    vec4 h;
    for(int k=0;k<4;k++){
        ivec2 c=clamp(cell+ivec2(k&1,k>>1),ivec2(0),ivec2(grid.x-1));
        h[k]=landscapeHeight16(texelFetch(FarLandscape,landGrid.w+records+4*(c.y*grid.x+c.x)).r);
    }
    return f.x+f.y<1.?h.x+f.x*(h.y-h.x)+f.y*(h.z-h.x):
           h.w+(1.-f.x)*(h.z-h.w)+(1.-f.y)*(h.y-h.w);
}
// Distant color is an estimate over a 32-block footprint. Interpolate its
// linear averages at sample centers so biome boundaries do not form squares.
vec4 distantColor(vec2 worldXZ,float mip){
    int previous=landscapeOffset;
    landscapeOffset=landGrid.w;
    int levels=int(LAND_WORD(19));
    float level=clamp(mip-4.-log2(eyePitch.w),0.,float(levels-1));
    int l=int(floor(level));
    vec4 color=vec4(0);
    for(int dl=0;dl<2;dl++){
        int lod=min(l+dl,levels-1),scale=1<<lod;
        vec2 gridPosition=worldXZ/(eyePitch.w*float(scale))-.5;
        ivec2 cell=ivec2(floor(gridPosition));vec2 f=fract(gridPosition);
        for(int k=0;k<4;k++){
            ivec2 corner=ivec2(k&1,k>>1);
            ivec2 c=clamp((cell+corner)*scale,ivec2(0),ivec2(grid.x-1));
            vec2 w=mix(1.-f,f,vec2(corner));
            color+=landscapeFiltered(c,0,lod)*w.x*w.y*(dl==0?1.-fract(level):fract(level));
        }
        if(fract(level)==0.)break;
    }
    landscapeOffset=previous;
    return vec4(color.a>0.?color.rgb/color.a:vec3(0),color.a);
}
bool landTriangle(vec4 heights,vec3 o,vec3 d,vec2 anchor,float pitch,
                  float low,float high,bool upper,out float t,out vec3 normal){
    float gx=(upper?heights.w-heights.z:heights.y-heights.x)/pitch;
    float gz=(upper?heights.w-heights.y:heights.z-heights.x)/pitch;
    vec2 base=upper?anchor+pitch:anchor;
    float intercept=upper?heights.w:heights.x;
    float denom=d.y-gx*d.x-gz*d.z;
    if(denom>=-1.e-8)return false;
    t=(intercept+dot(o.xz-base,vec2(gx,gz))-o.y)/denom;
    if(t<low || t>=high)return false;
    vec2 uv=(o.xz+t*d.xz-anchor)/pitch;
    if(upper ? uv.x+uv.y<1. : uv.x+uv.y>=1.)return false;
    normal=normalize(vec3(-gx,1.,-gz));return true;
}

bool landRay(vec3 eye,vec3 d,float low,float high,float cone,bool checkOwner,vec2 landOrigin,float pitch,ivec2 counts,out SceneHit hit){
    vec3 o=vec3(eye.x-landOrigin.x,eye.y,eye.z-landOrigin.y);
    if(!farSlab(o.x,d.x,0.,float(counts.x)*pitch,low,high) ||
       !farSlab(o.z,d.z,0.,float(counts.y)*pitch,low,high) ||
       !farSlab(o.y,d.y,-64.001,320.001,low,high))return false;
    vec2 shifted=o.xz-.5*pitch;
    bool transition=landscapeOffset==0 && landGrid.w!=0;
    ivec2 cell=ivec2(farCell(shifted.x+low*d.x,d.x,pitch),farCell(shifted.y+low*d.z,d.z,pitch));
    float start=low;
    for(int i=0;i<counts.x+counts.y+6 && start<high;i++){
        int step=1;ivec2 base=cell;
        if(all(greaterThanEqual(cell,ivec2(0)))){
            ivec2 group=cell/16;
            float mn,mx;
            vec2 edges=vec2(farNext(shifted.x,d.x,group.x*16,16,pitch),farNext(shifted.y,d.z,group.y*16,16,pitch));
            float last=min(high,min(edges.x,edges.y));
            vec2 ys=o.y+d.y*vec2(start,last);
            bool exterior=transition && any(greaterThanEqual((group+1)*16,counts));
            if(!exterior && (!landscapeRange(group,mn,mx) || min(ys.x,ys.y)>mx+.001 || max(ys.x,ys.y)<mn-.001)){
                base=group*16;step=16;
            }
        }
        vec2 edges=vec2(farNext(shifted.x,d.x,base.x,step,pitch),farNext(shifted.y,d.z,base.y,step,pitch));
        float last=min(high,min(edges.x,edges.y));
        if(step==1 && last>start){
            vec4 ground,top;bool valid=true;
            for(int k=0;k<4;k++){
                ivec2 vertex=cell+ivec2(k&1,k>>1);
                ivec2 c=clamp(vertex,ivec2(0),counts-1);
                float g,h,a;
                if(!landscapeSample(c,g,h,a))valid=false;
                if(transition && any(notEqual(vertex,c))){
                    g=exteriorHeight(landOrigin+(vec2(vertex)+.5)*pitch);h=g;
                }
                ground[k]=g;top[k]=h;
            }
            if(valid){
                float best=last;bool found=false;
                for(int layer=0;layer<=1;layer++)for(int tri=0;tri<2;tri++){
                    vec2 anchor=(vec2(cell)+.5)*pitch;float t;vec3 n;
                    if(!landTriangle(layer==0?ground:top,o,d,anchor,pitch,start,best,tri!=0,t,n))continue;
                    vec3 p=o+t*d;ivec2 c=clamp(ivec2(floor(p.xz/pitch)),ivec2(0),counts-1);
                    if(inSurface(ivec2(floor((eye+t*d).xz-surfaceOrigin.xz))))continue;
                    if(landscapeOffset!=0 && middleCovers((eye+t*d).xz))continue;
                    if(checkOwner&&farVanillaOwns(eye+t*d-vec3(0,.01,0)))continue;
                    float ah,at,fraction;landscapeSample(c,ah,at,fraction);
                    if(layer!=0 && (fraction<=0. || at<=ah))continue;
                    float lod=log2(max(1.,16.*cone*t));
                    vec2 worldXZ=p.xz+landOrigin;
                    vec4 texel;
                    if(landscapeOffset!=0)texel=distantColor(worldXZ,lod);
                    else texel=landscapeColor(c,layer!=0,fract(p),vec3(0,1,0),lod);
                    if(landscapeOffset==0 && layer!=0 && fraction<1.){
                        vec4 under=landscapeColor(c,false,fract(p),vec3(0,1,0),lod);
                        texel=mix(under,texel,fraction);
                    }
                    if(transition && middleEdge(worldXZ)<2.*eyePitch.w && (LAND_WORD(landscapeAt(c)+3)&0x40000000u)!=0u)
                        texel=mix(texel,distantColor(worldXZ,lod),edgeBlend(worldXZ));
                    hit=SceneHit(t,n,texel,0xfffffffeu,false);found=true;best=t;
                }
                if(found)return true;
            }
        }
        if(last>=high)break;
        bool ix=edges.x<=edges.y, iz=edges.y<=edges.x;
        ivec2 side=ivec2(floor((shifted+last*d.xz)/pitch));
        cell.x=ix?(d.x>0.?base.x+step:base.x-1):clamp(side.x,base.x,base.x+step-1);
        cell.y=iz?(d.z>0.?base.y+step:base.y-1):clamp(side.y,base.y,base.y+step-1);
        start=max(last,start);
    }
    return false;
}
