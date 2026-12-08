// MTL1 words produced by native_materials.py; source texels remain RGBA8.
#ifndef PRISM_MATERIAL_WORD
#error PRISM_MATERIAL_WORD must index the MTL1 storage buffer
#endif
struct PrismMaterialSample { vec3 albedo; float alpha; int alphaMode; uint vanillaStateEmission; uint bakedQuadEmission; };
vec3 prismDecodeSrgb(vec3 s){
    return mix(s/12.92,pow((s+.055)/1.055,vec3(2.4)),greaterThan(s,vec3(.04045)));
}
PrismMaterialSample prismSampleNativeMaterial(uint id,vec2 uv) {
    uint at=4u+8u*id;
    uvec2 size=uvec2(PRISM_MATERIAL_WORD(at),PRISM_MATERIAL_WORD(at+1u));
    uvec2 p=uvec2(clamp(floor(uv*vec2(size)),vec2(0),vec2(size)-1.));
    uint pixel=PRISM_MATERIAL_WORD(2u)+PRISM_MATERIAL_WORD(at+2u)+p.y*size.x+p.x;
    uint rgba=PRISM_MATERIAL_WORD(pixel), tint=PRISM_MATERIAL_WORD(at+4u);
    vec3 srgb=vec3(rgba&255u,(rgba>>8u)&255u,(rgba>>16u)&255u)/255.;
    vec3 tintRgb=vec3((tint>>16u)&255u,(tint>>8u)&255u,tint&255u)/255.;
    return PrismMaterialSample(prismDecodeSrgb(srgb)*prismDecodeSrgb(tintRgb),float(rgba>>24u)/255.,
        int(PRISM_MATERIAL_WORD(at+3u)),PRISM_MATERIAL_WORD(at+5u),PRISM_MATERIAL_WORD(at+6u));
}
// Alpha blending/refractive transports must evaluate their own dielectric path;
// they are not treated as opaque when only validating solid/cutout geometry.
bool prismAcceptOpaqueOrCutout(uint id,vec2 uv){
    if(id>=PRISM_MATERIAL_WORD(1u))return false;
    PrismMaterialSample m=prismSampleNativeMaterial(id,uv);
    return m.alphaMode==0 || (m.alphaMode==1 && m.alpha>=.5);
}
