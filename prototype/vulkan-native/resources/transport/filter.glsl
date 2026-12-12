// MTL1 stores sRGB RGBA8 at level zero. Later levels are linear RGB10
// with a separate 8-bit coverage plane for cutouts. Filter premultiplied
// color so unpainted pixels outside a sprite do not darken its edges.
struct MaterialLevel {
    uint data;
    ivec2 size;
    bool base,cutout;
};
vec3 tintColor(uint id){
    uint word=PRISM_MATERIAL_WORD(4u+8u*id+4u);
    return prismDecodeSrgb(vec3((word>>16u)&255u,(word>>8u)&255u,word&255u)/255.);
}
float mipCoverage(uint data,ivec2 size,uint index){
    uint word=material[data+uint(size.x*size.y)+index/4u];
    return float((word>>((index&3u)*8u))&255u)/255.;
}
vec4 fetchColor(MaterialLevel level,ivec2 coord){
    ivec2 p=clamp(coord,ivec2(0),level.size-1);
    uint index=uint(p.x+p.y*level.size.x);
    float a=1.;
    vec3 c;
    if(level.base){
        uint word=PRISM_MATERIAL_WORD(level.data+index);
        c=prismDecodeSrgb(vec3(word&255u,(word>>8u)&255u,(word>>16u)&255u)/255.);
        if(level.cutout)a=float(word>>24u)/255.;
    }else{
        uint word=material[level.data+index];
        c=vec3(word&1023u,(word>>10u)&1023u,word>>20u)*(1./1023.);
#ifdef PRISM_BILINEAR
        if(level.cutout)a=mipCoverage(level.data,level.size,index);
#endif
    }
#ifdef PRISM_BILINEAR
    return vec4(c*a,a);
#else
    return vec4(c,a);
#endif
}
vec3 unassociatedColor(vec4 value){
    return value.a>0.?value.rgb/value.a:vec3(0);
}
vec4 interpolateFootprint(vec4 a,vec4 b,vec4 c,vec4 d,vec2 f){
    return mix(mix(a,b,f.x),mix(c,d,f.x),f.y);
}

#if defined(PRISM_COLLABORATIVE) && defined(PASS_VISIBILITY)
// Work distribution depends only on the active lanes and texture addresses.
// Pixel order within the subgroup is deliberately unspecified. Share a
// rectangular tile when all requests fit, otherwise try a group of four.
bool fullBlock(uvec4 mask,uint first,uint bits){
    return ((mask[first>>5u]>>(first&31u))&bits)==bits;
}
vec4 sharedFootprint(MaterialLevel level,ivec2 base,ivec2 low,uint first,uint width,vec2 f){
    uint local=gl_SubgroupInvocationID-first;
    ivec2 tap=low+ivec2(local%width,local/width);
    vec4 color=fetchColor(level,tap);
    ivec2 offset=base-low;
    uint src=first+uint(offset.y)*width+uint(offset.x);
    return interpolateFootprint(subgroupShuffle(color,src),subgroupShuffle(color,src+1u),
        subgroupShuffle(color,src+width),subgroupShuffle(color,src+width+1u),f);
}
bool shareTaps(uint id,MaterialLevel level,ivec2 base,vec2 f,out vec4 result){
    uint lane=gl_SubgroupInvocationID,first=lane&~15u;
    uvec4 live=subgroupBallot(true);
    if(fullBlock(live,first,65535u)){
        uvec4 same=subgroupBallot(id==subgroupShuffle(id,first));
        if(fullBlock(same,first,65535u)){
            ivec4 bounds=ivec4(base,-base);
            for(uint stride=1u;stride<16u;stride*=2u)
                bounds=min(bounds,subgroupShuffle(bounds,lane^stride));
            ivec2 low=bounds.xy,span=2-bounds.zw-low;
            uint width=span.x>4?8u:(span.y>4?2u:4u);
            if(uint(span.x)<=width && uint(span.y)<=16u/width){
                result=sharedFootprint(level,base,low,first,width,f);
                return true;
            }
        }
    }
    first=lane&~3u;
    live=subgroupBallot(true);
    if(fullBlock(live,first,15u)){
        uint other=subgroupShuffle(id,first);
        ivec2 start=subgroupShuffle(base,first);
        if(fullBlock(subgroupBallot(id==other && all(equal(base,start))),first,15u)){
            result=sharedFootprint(level,base,start,first,2u,f);
            return true;
        }
    }
    return false;
}
#endif

vec4 sampleLevel(uint id,MaterialLevel level,vec2 uv){
    vec2 pos=clamp(uv,vec2(0),vec2(1))*vec2(level.size);
#ifdef PRISM_BILINEAR
    pos-=.5;
    ivec2 base=ivec2(floor(pos));
    vec2 f=fract(pos);
#if defined(PRISM_COLLABORATIVE) && defined(PASS_VISIBILITY)
    vec4 sharedColor;
    if(level.base && shareTaps(id,level,base,f,sharedColor))return sharedColor;
#endif
    return interpolateFootprint(fetchColor(level,base),fetchColor(level,base+ivec2(1,0)),
        fetchColor(level,base+ivec2(0,1)),fetchColor(level,base+1),f);
#else
    return fetchColor(level,ivec2(pos));
#endif
}
PrismMaterialSample prismSampleNativeMaterial(uint id,vec2 uv){
    uint at=4u+8u*id;
    ivec2 size=ivec2(PRISM_MATERIAL_WORD(at),PRISM_MATERIAL_WORD(at+1u));
    uint pixels=PRISM_MATERIAL_WORD(2u)+PRISM_MATERIAL_WORD(at+2u);
    int mode=int(PRISM_MATERIAL_WORD(at+3u));
    vec4 value=sampleLevel(id,MaterialLevel(pixels,size,true,mode==1),uv);
#ifdef PRISM_BILINEAR
    value.rgb=unassociatedColor(value);
#endif
    return PrismMaterialSample(value.rgb*tintColor(id),value.a,mode,
        PRISM_MATERIAL_WORD(at+5u),PRISM_MATERIAL_WORD(at+6u));
}
