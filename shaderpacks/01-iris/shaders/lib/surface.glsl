#include "/lib/color.glsl"

uniform sampler2D colortex0;
uniform sampler2D colortex1;
uniform sampler2D colortex2;
uniform sampler2D depthtex1;
uniform mat4 gbufferProjection;
uniform mat4 gbufferProjectionInverse;
uniform mat4 gbufferModelView;
uniform mat4 gbufferModelViewInverse;

struct Surface {
    vec3 view;
    vec3 position;
    vec3 normal;
    vec4 material;
    float emission;
};

vec2 pixelUv(ivec2 pixel, ivec2 size) {
    return (vec2(pixel) + 0.5) / vec2(size);
}

bool insidePixel(ivec2 pixel, ivec2 size) {
    return all(greaterThanEqual(pixel, ivec2(0))) && all(lessThan(pixel, size));
}

bool projectUv(vec4 clip, out vec2 uv) {
    if (clip.w <= 0.001) return false;
    uv = clip.xy / clip.w * 0.5 + 0.5;
    return all(greaterThanEqual(uv, vec2(0.0))) && all(lessThan(uv, vec2(1.0)));
}

bool loadSurface(ivec2 pixel, out Surface surface) {
    float depth = texelFetch(depthtex1, pixel, 0).r;
    vec4 geometry = texelFetch(colortex2, pixel, 0);
    // Match the terrain write to the opaque depth, excluding anything drawn over it.
    if (depth <= 0.0 || depth >= 1.0 || abs(depth - geometry.z) > 0.0000002) return false;
    vec2 uv = pixelUv(pixel, textureSize(depthtex1, 0));
    vec4 view = gbufferProjectionInverse * vec4(uv * 2.0 - 1.0, depth * 2.0 - 1.0, 1.0);
    surface.view = view.xyz / view.w;
    surface.position = (gbufferModelViewInverse * vec4(surface.view, 1.0)).xyz;
    surface.normal = decodeNormal(geometry.xy);
    surface.material = texelFetch(colortex1, pixel, 0);
    surface.emission = geometry.w;
    return true;
}

ivec2 fullPixel(ivec2 pixel, ivec2 samplingSize) {
    return ivec2(pixelUv(pixel, samplingSize) * vec2(textureSize(depthtex1, 0)));
}
