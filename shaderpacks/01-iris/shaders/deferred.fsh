#version 330 compatibility
/* RENDERTARGETS: 3,4 */
/*
const int colortex0Format = RGBA8;
const int colortex1Format = RGBA16F;
const int colortex2Format = RGBA32F;
const int colortex3Format = RGBA32F;
const int colortex4Format = RGBA16F;
const int colortex5Format = RGBA32F;
const int colortex6Format = RGBA16F;
const int colortex7Format = RGBA16F;
*/
const bool colortex5Clear = false;
const bool colortex6Clear = false;
const bool colortex7Clear = false;

#include "/lib/restir.glsl"
#include "/lib/history.glsl"

uniform sampler2D colortex3;
uniform sampler2D colortex5;
layout(location = 0) out vec4 selectedBounce;
layout(location = 1) out vec4 receiverHistory;

void main() {
    selectedBounce = vec4(0.0);
    receiverHistory = vec4(0.0);
    if (GI_STRENGTH <= 0.0) return;

    ivec2 pixel = ivec2(gl_FragCoord.xy);
    ivec2 size = textureSize(colortex3, 0);
    Surface receiver;
    if (!loadSurface(fullPixel(pixel, size), receiver) || -receiver.view.z > MAX_VIEW_DEPTH
        || receiver.material.a < 0.02) return;

    uint rng = initRandom(pixel, 0u);
    Reservoir reservoir = Reservoir(vec3(0.0), vec3(0.0), 0.0, 0.0);
    vec3 direction = sampleDiffuse(receiver.normal, rng);
    float jitter = nextRandom(rng);
    Surface hit;
    ivec2 hitPixel;
    if (findBounce(receiver, direction, jitter, hitPixel, hit)) {
        float density = areaDensity(receiver, hit);
        if (density > 0.0) {
            vec3 outgoing = bouncedRadiance(hitPixel, hit);
            // Cosine-weighted direction sampling, converted to area at the hit.
            vec3 contribution = outgoing * density;
            addCandidate(reservoir, hit.position, contribution, targetValue(outgoing), 1.0, rng);
        }
    }
    reservoir.count = 1.0;
#if GI_HISTORY > 0
    ivec2 previousPixel;
    vec3 cameraDelta;
    float historyCount;
    if (historyPixel(receiver, size, previousPixel, cameraDelta, historyCount)) {
        vec4 stored = texelFetch(colortex5, previousPixel, 0);
        stored.xyz -= cameraDelta;
        reuseReservoir(reservoir, receiver, stored, historyCount, rng);
    }
#endif
    selectedBounce = vec4(reservoir.position, reservoirWeight(reservoir));
    receiverHistory = vec4(encodeNormal(receiver.normal), -receiver.view.z, reservoir.count);
}
