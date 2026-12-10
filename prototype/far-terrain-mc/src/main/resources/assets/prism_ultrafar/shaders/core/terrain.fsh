#version 330
#extension GL_ARB_separate_shader_objects : require
#extension GL_ARB_gpu_shader5 : require
#define PRISM_FAR_SHADOWS 0
layout(std140) uniform FarCamera { mat4 unproject; vec4 eyePitch; vec4 rect; ivec4 grid; vec4 lightNear; vec4 surfaceOrigin; ivec4 surfaceSize; vec4 landBase; ivec4 landGrid; };
uniform usamplerBuffer FarTerrain;
uniform usamplerBuffer FarSurface;
uniform usamplerBuffer FarLandscape;
int landscapeOffset=0;
#define LAND_WORD(i) texelFetch(FarLandscape,landscapeOffset+(i)).r
#define FAR_WORD(i) texelFetch(FarTerrain,i).r
#define SURFACE_WORD(i) texelFetch(FarSurface,i).r
#include <prism_ultrafar:ownership.glsl>
#include <prism_ultrafar:terrain.glsl>
#include <prism_ultrafar:surface.glsl>
#include <prism_ultrafar:landscape_material.glsl>
#include <prism_ultrafar:scene.glsl>
layout(location=0) in vec2 ndc;
layout(location=0) out vec4 fragColor;

vec3 displayColor(vec3 linearColor){
    return mix(12.92*linearColor,1.055*pow(max(linearColor,vec3(0)),vec3(1./2.4))-.055,
               greaterThan(linearColor,vec3(.0031308)));
}
vec3 rayAt(vec2 p){
    vec4 v=unproject*vec4(p,.5,1.);
    return normalize(v.xyz/v.w);
}
void main(){
    vec2 dx=dFdx(ndc),dy=dFdy(ndc);
    vec3 center=rayAt(ndc);
    float cone=max(length(rayAt(ndc+dx)-center),length(rayAt(ndc+dy)-center));
    int samples=grid.w & 7;
    vec4 accumulated=vec4(0);
    for(int y=0;y<samples;++y)for(int x=0;x<samples;++x){
        vec2 offset=(vec2(x,y)+.5)/float(samples)-.5;
        vec3 d=rayAt(ndc+offset.x*dx+offset.y*dy);
        float transmittance=1.,nearT=0.;
        // A second hit supplies the lake bed behind a translucent water face.
        for(int layer=0;layer<2;layer++){
            SceneHit h;
            if(!sceneTrace(eyePitch.xyz,d,nearT,1.e8,cone,true,h))break;
            float shade=h.normal.y>.5?1.:(h.normal.y<-.5?.5:mix(.8,.6,abs(h.normal.x)));
            if(h.state==0xfffffffeu)shade=dot(h.normal*h.normal,vec3(.6,1.,.8));
#if PRISM_FAR_SHADOWS
            if(dot(h.normal,lightNear.xyz)>0.){
                SceneHit blocker;
                if(sceneTrace(eyePitch.xyz+d*h.t+h.normal*.02,lightNear.xyz,.001,1.e8,cone,false,blocker))shade*=.65;
            }
#endif
            vec3 color=farEnvironmentFog(displayColor(h.texel.rgb)*shade,h.t);
            float alpha=h.authoritative && (surfaceFlags(h.state)&2u)!=0u?h.texel.a:1.;
            accumulated+=vec4(color,1.)*(alpha*transmittance);
            if(alpha>=1.)break;
            transmittance*=1.-alpha;
            nearT=h.t+max(.001,h.t*2.e-7);
        }
    }
    if(accumulated.a==0.)discard;
    fragColor=vec4(accumulated.rgb/accumulated.a,accumulated.a/float(samples*samples));
}
