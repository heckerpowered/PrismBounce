#version 330 compatibility
/* RENDERTARGETS: 11,12,13,14 */
#include "/lib/options.glsl"
#include "/lib/surface.glsl"
#include "/lib/voxel_grid.glsl"

uniform sampler2D colortex4;
uniform sampler2D colortex10;
layout(location = 0) out vec4 noisyHdr;
layout(location = 1) out vec4 diffuseAlbedo;
layout(location = 2) out vec4 specularAlbedo;
layout(location = 3) out vec4 normalRoughness;

vec3 resolveNoisyIndirect(ivec2 pixel, Surface receiver) {
    ivec2 size = textureSize(colortex10, 0);
    vec2 samplePosition = pixelUv(pixel, textureSize(depthtex1, 0)) * vec2(size) - 0.5;
    ivec2 center = ivec2(round(samplePosition));
    vec3 sum = vec3(0.0);
    float weightSum = 0.0;
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            ivec2 tap = center + ivec2(x, y);
            if (!insidePixel(tap, size)) continue;
            vec4 geometry = texelFetch(colortex4, tap, 0);
            if (geometry.w <= 0.0 || dot(receiver.normal, decodeNormal(geometry.xy)) < 0.95) continue;
            vec2 offset = vec2(tap) - samplePosition;
            float relativeDepth = abs(geometry.z + receiver.view.z) / (0.15 + geometry.z * 0.02);
            float weight = exp2(-dot(offset, offset) * 0.85 - relativeDepth * 3.0);
            sum += texelFetch(colortex10, tap, 0).rgb * weight;
            weightSum += weight;
        }
    }
    return sum / max(weightSum, 0.001);
}

void main() {
    ivec2 pixel = ivec2(gl_FragCoord.xy);
    vec3 base = fromSrgb(texelFetch(colortex0, pixel, 0).rgb);
    noisyHdr = vec4(base, 1.0);
    diffuseAlbedo = vec4(0.0);
    specularAlbedo = vec4(0.0);
    normalRoughness = vec4(0.0, 0.0, 1.0, 1.0);
    Surface receiver;
    if (!loadSurface(pixel, receiver) || receiver.material.a < 0.02) return;

    diffuseAlbedo = vec4(receiver.material.rgb, 1.0);
    normalRoughness = vec4(receiver.normal, 1.0);
    if (GI_STRENGTH <= 0.0) return;

    vec3 gridPosition = gridCoordinate(receiver.position);
    vec3 edgeDistance = min(gridPosition, vec3(VOXEL_SIZE) - gridPosition);
    float fade = smoothstep(1.0, 6.0, min(min(edgeDistance.x, edgeDistance.y), edgeDistance.z));
    vec3 bounce = resolveNoisyIndirect(pixel, receiver) * receiver.material.rgb
        * receiver.material.a * GI_STRENGTH * fade;
    noisyHdr = vec4(base + bounce, 1.0);
}
