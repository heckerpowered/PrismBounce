#version 330
#extension GL_ARB_separate_shader_objects : require
layout(std140) uniform FarCamera { mat4 unproject; vec4 eyePitch; vec4 rect; ivec4 grid; vec4 lightNear; vec4 surfaceOrigin; ivec4 surfaceSize; vec4 landBase; ivec4 landGrid; };
layout(location=0) out vec2 ndc;
void main(){
    const vec2 corners[6]=vec2[6](vec2(0,0),vec2(1,0),vec2(1,1),vec2(0,0),vec2(1,1),vec2(0,1));
    ndc=mix(rect.xy,rect.zw,corners[gl_VertexIndex]);gl_Position=vec4(ndc,0.,1.);
}
