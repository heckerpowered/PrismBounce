// Optional standalone binding; or replace ATLAS(i) with a renderer's
// existing uint storage buffer base offset + i, and remove this binding.
layout(std430,set=0,binding=10) readonly buffer BlockAtlas { uint blockAtlas[]; };
#define ATLAS(i) blockAtlas[i]

vec2 blockFaceUV(vec3 p, vec3 n, out uint face) {
    // Sample inside the entered cell, stable at exact block edges.
    vec3 f=clamp(fract(p - n*.0001),vec3(0),vec3(.999999));
    if(n.x>.5){face=0u;return vec2(1.-f.z,1.-f.y);}
    if(n.x<-.5){face=1u;return vec2(f.z,1.-f.y);}
    if(n.y>.5){face=2u;return f.xz;}
    if(n.y<-.5){face=3u;return vec2(f.x,1.-f.z);}
    if(n.z>.5){face=4u;return vec2(f.x,1.-f.y);}
    face=5u;return vec2(1.-f.x,1.-f.y);
}

vec3 blockAlbedo(uint materialId,vec3 p,vec3 n,vec3 fallbackLinear) {
    uint count=ATLAS(0u);
    if(materialId==0u||materialId>=count)return fallbackLinear;
    uint face;
    vec2 uv=blockFaceUV(p,n,face);
    uint tile=ATLAS(1u + 6u*materialId + face);
    if(tile==0u)return fallbackLinear;
    uvec2 texel=uvec2(clamp(floor(uv*16.),vec2(0),vec2(15)));
    uint bits=ATLAS(1u + 6u*count + 256u*tile + 16u*texel.y + texel.x);
    vec3 s=vec3(bits&255u,(bits>>8u)&255u,(bits>>16u)&255u)/255.;
    // Atlas alpha is preserved for eventual cutout geometry, not used as
    // transmission for this solid-voxel preview.
    if((bits>>24u)==0u)return fallbackLinear;
    return mix(s/12.92,pow((s+.055)/1.055,vec3(2.4)),greaterThan(s,vec3(.04045)));
}
