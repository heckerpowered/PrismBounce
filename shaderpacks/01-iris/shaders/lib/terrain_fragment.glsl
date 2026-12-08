#include "/lib/color.glsl"

in vec2 atlasUv;
in vec2 lightUv;
in vec4 tint;
in vec3 viewPosition;
uniform sampler2D gtexture;
uniform sampler2D lightmap;
uniform float alphaTestRef;
uniform vec3 fogColor;
uniform float fogStart;
uniform float fogEnd;
uniform int fogShape;
layout(location = 0) out vec4 sceneOutput;
#ifdef GI_TERRAIN
in vec3 worldNormal;
flat in float emission;
layout(location = 1) out vec4 materialOutput;
layout(location = 2) out vec4 geometryOutput;
#endif

void main() {
    vec4 texel = texture(gtexture, atlasUv) * tint;
    if (texel.a <= max(alphaTestRef, 0.001)) discard;
    vec3 lit = texel.rgb * texture(lightmap, lightUv).rgb;
    float radialDistance = length(viewPosition);
    float cylinderDistance = max(length(viewPosition.xz), abs(viewPosition.y));
    float fogDistance = fogShape == 1 ? cylinderDistance : radialDistance;
    float visibility = fogEnd > fogStart
        ? 1.0 - smoothstep(fogStart, fogEnd, fogDistance) : 1.0;
    sceneOutput = vec4(mix(fogColor, lit, visibility), texel.a);
#ifdef GI_TERRAIN
    materialOutput = vec4(fromSrgb(texel.rgb), visibility);
    geometryOutput = vec4(encodeNormal(normalize(worldNormal)), gl_FragCoord.z, emission);
#endif
}
