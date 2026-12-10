// Ground and above-ground samples at the center of each pitch x pitch patch.
// This include shares the pure surfaceLinear()/surfaceUV() helpers; PFL uses its own TBO and atlas.
ivec2 landscapeOrigin(){return ivec2(LAND_WORD(4),LAND_WORD(5));}
ivec2 landscapeCells(){return ivec2(LAND_WORD(9),LAND_WORD(10));}
int landscapePitch(){return int(LAND_WORD(8));}
bool landscapeInside(ivec2 c){return all(greaterThanEqual(c,ivec2(0)))&&all(lessThan(c,landscapeCells()));}
int landscapeAt(ivec2 c){return int(LAND_WORD(11))+4*(c.y*landscapeCells().x+c.x);}
float landscapeHeight16(uint bits){
    int h=int(bits&65535u);
    return float(h>=32768?h-65536:h)/64.;
}
bool landscapeSample(ivec2 c,out float groundY,out float topY,out float cover){
    groundY=0.;topY=0.;cover=0.;
    if(!landscapeInside(c))return false;
    int a=landscapeAt(c);uint flags=LAND_WORD(a+3);
    if((flags>>31u)==0u)return false;
    uint h=LAND_WORD(a);groundY=landscapeHeight16(h);topY=landscapeHeight16(h>>16u);
    cover=float(flags&255u)/255.;
    return true;
}
float landscapeCanopyBase(ivec2 c){return landscapeInside(c)?landscapeHeight16(LAND_WORD(landscapeAt(c)+3)>>8u):0.;}
bool landscapeRange(ivec2 node,out float low,out float high){
    ivec2 size=(landscapeCells()+15)/16;
    low=0.;high=0.;
    if(any(lessThan(node,ivec2(0))) || any(greaterThanEqual(node,size)))return false;
    uint h=LAND_WORD(int(LAND_WORD(18))+3*int(LAND_WORD(19))+node.y*size.x+node.x);
    low=landscapeHeight16(h);high=landscapeHeight16(h>>16u);
    return low<=high;
}
vec4 landscapePremult(uint v){
    float a=float(v>>24u)/255.;
    return vec4(a*surfaceLinear(vec3(v&255u,(v>>8u)&255u,(v>>16u)&255u)/255.),a);
}
vec3 landscapeTint(uint kind,int biome){
    if(kind==0u)return vec3(1);
    uint rgb;
    if(kind<=3u)rgb=LAND_WORD(int(LAND_WORD(16))+biome*3+int(kind)-1);
    else if(kind==4u)rgb=0x619961u;
    else if(kind==5u)rgb=0x80a755u;
    else rgb=0x92c648u;
    return surfaceLinear(vec3((rgb>>16u)&255u,(rgb>>8u)&255u,rgb&255u)/255.);
}
vec4 landscapeSprite(uint layer,int biome,vec2 uv,int lod){
    int width=16>>lod;
    const int offsets[5]=int[5](0,256,320,336,340);
    ivec2 p=clamp(ivec2(floor(uv*float(width))),ivec2(0),ivec2(width-1));
    uint v=LAND_WORD(int(LAND_WORD(14))+341*int(layer&0xffffffu)+offsets[lod]+p.y*width+p.x);
    vec4 c=landscapePremult(v);c.rgb*=landscapeTint(layer>>24u,biome);
    return c;
}
vec4 landscapeMipWord(int offset,int width,ivec2 p,int band){
    return landscapePremult(LAND_WORD(offset+4*(p.y*width+p.x)+band));
}
vec4 landscapeFiltered(ivec2 c,int band,int level){
    int at=int(LAND_WORD(18))+3*level,offset=int(LAND_WORD(at)),width=int(LAND_WORD(at+1));
    if(level==0)return landscapeMipWord(offset,width,c,band);
    ivec2 last=ivec2(width,int(LAND_WORD(at+2)))-1;
    vec2 cell=clamp((vec2(c)+.5)*exp2(-float(level))-.5,vec2(0),vec2(last));
    ivec2 p=ivec2(floor(cell)),q=min(p+1,last);
    vec2 f=fract(cell);
    return mix(mix(landscapeMipWord(offset,width,p,band),landscapeMipWord(offset,width,ivec2(q.x,p.y),band),f.x),
               mix(landscapeMipWord(offset,width,ivec2(p.x,q.y),band),landscapeMipWord(offset,width,q,band),f.x),f.y);
}
uint landscapeState(ivec2 c,bool canopy){
    uint ids=LAND_WORD(landscapeAt(c)+1);
    return canopy?ids>>16u:ids&65535u;
}
uint landscapeFlags(ivec2 c,bool canopy){
    return LAND_WORD(int(LAND_WORD(12))+14*int(landscapeState(c,canopy)));
}
// mip is log2(projected world footprint in native 16px/box texels). Result is straight linear RGBA.
// Patch coverage (from landscapeSample) remains a separate geometric weight.
vec4 landscapeColor(ivec2 c,bool canopy,vec3 local,vec3 normal,float mip){
    if(!landscapeInside(c))return vec4(0);
    int record=landscapeAt(c);uint colors=LAND_WORD(record+2);
    int biome=canopy?int(colors>>16u):int(colors&65535u);
    int face;vec2 uv=surfaceUV(local,normal,face);
    int state=int(landscapeState(c,canopy));
    int a=int(LAND_WORD(12))+14*state+2+2*face;
    float fine=clamp(mip,0.,4.),area=smoothstep(3.,4.,fine);
    vec4 col=vec4(0);
    if(area<1.){
        uint layers[2]=uint[2](LAND_WORD(a),LAND_WORD(a+1));
        int l=int(floor(fine));
        for(int i=0;i<2;i++){
            if(layers[i]==0u)continue;
            vec4 v=landscapeSprite(layers[i],biome,uv,l);
            if(l<4 && fract(fine)>0.)v=mix(v,landscapeSprite(layers[i],biome,uv,l+1),fract(fine));
            col+=v;
        }
    }
    if(area>0.){
        int band=(canopy?2:0)+(face==2||face==3?0:1);
        float world=clamp(mip-4.-log2(float(landscapePitch())),0.,float(int(LAND_WORD(19))-1));
        int l=int(floor(world));
        vec4 avg=landscapeFiltered(c,band,l);
        if(l+1<int(LAND_WORD(19)) && fract(world)>0.)avg=mix(avg,landscapeFiltered(c,band,l+1),fract(world));
        col=mix(col,avg,area);
    }
    return vec4(col.a>0.?col.rgb/col.a:vec3(0),clamp(col.a,0.,1.));
}
