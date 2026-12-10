#version 330
#extension GL_ARB_separate_shader_objects : require
#extension GL_ARB_gpu_shader5 : require
layout(std140) uniform FarCamera { mat4 unproject; vec4 eyePitch; vec4 rect; ivec4 grid; vec4 lightNear; };
uniform usamplerBuffer FarTerrain;
#define FAR_WORD(i) texelFetch(FarTerrain,i).r
#include <prism_ultrafar:terrain.glsl>
layout(location=0) in vec2 ndc;
layout(location=0) out vec4 fragColor;
void main(){
    vec2 dx=dFdx(ndc),dy=dFdy(ndc);
    int samples=grid.w & 7, hits=0; vec3 color=vec3(0);
    for(int y=0;y<samples;++y)for(int x=0;x<samples;++x){
        vec2 offset=(vec2(x,y)+.5)/float(samples)-.5;
        vec4 v=unproject*vec4(ndc+offset.x*dx+offset.y*dy,.5,1.);
        vec3 dir=normalize(v.xyz/v.w); FarHit h;
        float nearT=lightNear.w/max(max(abs(dir.x),abs(dir.z)),1e-9);
        if(!farTrace(eyePitch.xyz,dir,nearT,1.e8,grid.x,eyePitch.w,grid.y,grid.z!=0,h))continue;
        vec3 p=eyePitch.xyz+dir*h.t, sun=lightNear.xyz;
        float direct=max(dot(sun,h.normal),0.);
        if((grid.w&8)!=0 && direct>0.){
            FarHit blocker;
            if(farTrace(p+h.normal*.05,sun,0.,1.e8,grid.x,eyePitch.w,grid.y,grid.z!=0,blocker))direct=0.;
        }
        color+=farAlbedo(p.y)*(.48+.50*direct);++hits;
    }
    if(hits==0)discard;
    fragColor=vec4(color/float(hits),float(hits)/float(samples*samples));
}
