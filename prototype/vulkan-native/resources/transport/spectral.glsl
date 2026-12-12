// A path has one hero and three equidistant companions, all using the
// same geometric draws. The proposal is uniform on [380,780) nanometres.
struct PathWeight { vec4 beta; float hero; bool singleWavelength; };
PathWeight initialWeight(uint stream){
    return PathWeight(vec4(1),float(hash(stream^0xc860d3bfu)>>8)/16777216.,false);
}
#ifdef PRISM_SPECTRAL
// The first dispersive event selects the uniformly sampled hero. Cancel
// the packet average once, even across several subsequent refractions.
void isolateHero(inout PathWeight w){
    if(w.singleWavelength)return;
    w.beta=vec4(4.*w.beta.x,0.,0.,0.);
    w.singleWavelength=true;
}

uint spectrumTable(){return material[transportTable()+4u];}
vec3 coefficientRow(uint base,float t){
    return mix(scenePoint(base),scenePoint(base+3u),t);
}
vec3 coefficients(vec3 rgb){
    uint header=spectrumTable(),n=material[header+1u],scale=material[header+2u];
    uint channel=rgb.z>=max(rgb.x,rgb.y)?2u:rgb.y>=rgb.x?1u:0u;
    float z=rgb[channel];
    uint lo=0u,hi=n-1u;
    while(lo+1u<hi){
        uint mid=(lo+hi)/2u;
        if(uintBitsToFloat(material[scale+mid])<=z)lo=mid;else hi=mid;
    }
    vec2 range=uintBitsToFloat(uvec2(material[scale+lo],material[scale+hi]));
    vec2 xy=vec2(rgb[(channel+1u)%3u],rgb[(channel+2u)%3u])*float(n-1u)/z;
    uvec2 cell=min(uvec2(xy),uvec2(n-2u));
    vec2 uv=xy-vec2(cell);
    uint stride=3u*n;
    uint offset=scale+n+3u*(((channel*n+lo)*n+cell.y)*n+cell.x);
    vec3 a=mix(coefficientRow(offset,uv.x),coefficientRow(offset+stride,uv.x),uv.y);
    offset+=stride*n;
    vec3 b=mix(coefficientRow(offset,uv.x),coefficientRow(offset+stride,uv.x),uv.y);
    return mix(a,b,clamp((z-range.x)/(range.y-range.x),0.,1.));
}
vec4 wavelengths(float hero){return fract(hero+vec4(0,.25,.5,.75));}
vec4 upsample(vec3 rgb,float hero){
    rgb=max(vec3(0),rgb);
    float highest=max(rgb.r,max(rgb.g,rgb.b));
    if(highest-min(rgb.r,min(rgb.g,rgb.b))<1.e-7)return vec4(highest);
    float scale=highest>1.?2.*highest:1.;
    vec3 abc=coefficients(rgb/scale);
    vec4 nm=380.+400.*wavelengths(hero);
    vec4 t=fma(fma(vec4(abc.x),nm,vec4(abc.y)),nm,vec4(abc.z));
    return (.5*scale)*(1.+t*inversesqrt(1.+t*t));
}
#endif

void attenuate(inout PathWeight w,vec3 rgb){
#ifdef PRISM_SPECTRAL
    w.beta*=upsample(rgb,w.hero);
#else
    w.beta.xyz*=rgb;
#endif
}

vec3 contribution(PathWeight w,vec3 light){
#ifdef PRISM_SPECTRAL
    vec4 packet=w.beta*upsample(light,w.hero);
    vec4 samples=80.*wavelengths(w.hero);
    vec3 result=vec3(0);
    for(int i=0;i<4;i++){
        uint k=min(79u,uint(samples[i]));
        vec3 response=coefficientRow(material[spectrumTable()]+3u*k,samples[i]-float(k));
        result+=response*packet[i];
    }
    return .25*result;
#else
    return w.beta.xyz*light;
#endif
}
