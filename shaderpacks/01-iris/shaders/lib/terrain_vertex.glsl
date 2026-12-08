out vec2 atlasUv;
out vec2 lightUv;
out vec4 tint;
out vec3 viewPosition;
#ifdef GI_TERRAIN
attribute vec4 mc_Entity;
uniform mat4 gbufferModelViewInverse;
out vec3 worldNormal;
flat out float emission;
#endif

void main() {
    vec4 viewVertex = gl_ModelViewMatrix * gl_Vertex;
    gl_Position = gl_ProjectionMatrix * viewVertex;
    viewPosition = viewVertex.xyz;
    atlasUv = (gl_TextureMatrix[0] * gl_MultiTexCoord0).xy;
    lightUv = (gl_TextureMatrix[1] * gl_MultiTexCoord1).xy;
    tint = gl_Color;
#ifdef GI_TERRAIN
    worldNormal = mat3(gbufferModelViewInverse) * (gl_NormalMatrix * gl_Normal);
    emission = mc_Entity.x == 101.0 ? 2.4 : (mc_Entity.x == 102.0 ? 0.85 : 0.0);
#endif
}
