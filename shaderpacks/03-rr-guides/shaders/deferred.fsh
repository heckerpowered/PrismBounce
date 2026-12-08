#version 430 compatibility
/* RENDERTARGETS: 3,4,8 */
/*
const int colortex0Format = RGBA8;
const int colortex1Format = RGBA16F;
const int colortex2Format = RGBA32F;
const int colortex3Format = RGBA32F;
const int colortex4Format = RGBA16F;
const int colortex5Format = RGBA32F;
const int colortex6Format = RGBA16F;
const int colortex7Format = RGBA16F;
const int colortex8Format = RGBA16F;
const int colortex9Format = RGBA16F;
const int colortex10Format = RGBA16F;
const int colortex11Format = RGBA16F;
const int colortex12Format = RGBA16F;
const int colortex13Format = RGBA16F;
const int colortex14Format = RGBA16F;
*/
const bool colortex5Clear = false;
const bool colortex6Clear = false;
const bool colortex7Clear = false;
const bool colortex9Clear = false;

#include "/lib/restir.glsl"
#include "/lib/history.glsl"

uniform sampler2D colortex3;
uniform sampler2D colortex5;
uniform sampler2D colortex9;
layout(location = 0) out vec4 selectedBounce;
layout(location = 1) out vec4 receiverHistory;
layout(location = 2) out vec4 selectedPayload;

void main() {
    selectedBounce = vec4(0.0);
    receiverHistory = vec4(0.0);
    selectedPayload = vec4(0.0);
    if (GI_STRENGTH <= 0.0) return;

    ivec2 pixel = ivec2(gl_FragCoord.xy);
    ivec2 size = textureSize(colortex3, 0);
    Surface receiver;
    if (!loadSurface(fullPixel(pixel, size), receiver) || receiver.material.a < 0.02
        || !insideGrid(ivec3(floor(gridCoordinate(receiver.position))))) return;

    uint rng = initRandom(pixel, 0u);
    Reservoir reservoir = Reservoir(vec3(0.0), vec4(0.0), 0.0, 0.0, 0.0);
    vec3 direction = sampleDiffuse(receiver.normal, rng);
    VoxelHit hit;
    if (traceVoxels(receiver.position + receiver.normal * RAY_BIAS, direction,
                    float(GI_DISTANCE), hit)) {
        float density = areaDensity(receiver, hit.position, hit.normal);
        if (density > 0.0) {
            vec3 outgoing = continuePath(hit, rng);
            // For a cosine-sampled start the area PDF cancels the first geometry term.
            addCandidate(reservoir, hit.position, vec4(outgoing, encodeHit(hit)),
                         targetValue(outgoing * density), targetValue(outgoing), 1.0, rng);
        }
    }
    reservoir.count = 1.0;
#if GI_HISTORY > 0
    ivec2 previousPixel;
    vec3 cameraDelta;
    float historyCount;
    if (historyPixel(receiver, size, previousPixel, cameraDelta, historyCount)) {
        vec4 stored = texelFetch(colortex5, previousPixel, 0);
        vec4 payload = texelFetch(colortex9, previousPixel, 0);
        stored.xyz -= cameraDelta;
        reuseReservoir(reservoir, receiver, stored, payload, historyCount, rng);
    }
#endif
    selectedBounce = vec4(reservoir.position, reservoirWeight(reservoir));
    receiverHistory = vec4(encodeNormal(receiver.normal), -receiver.view.z, reservoir.count);
    selectedPayload = reservoir.payload;
}
