#version 430 compatibility
/* RENDERTARGETS: 5,6,7,9,10 */
#include "/lib/restir.glsl"
#include "/lib/history.glsl"

uniform sampler2D colortex3;
uniform sampler2D colortex4;
uniform sampler2D colortex7;
uniform sampler2D colortex8;
layout(location = 0) out vec4 bounceHistory;
layout(location = 1) out vec4 receiverHistory;
layout(location = 2) out vec4 indirectLight;
layout(location = 3) out vec4 payloadHistory;
layout(location = 4) out vec4 noisyIndirectLight;

void main() {
    ivec2 pixel = ivec2(gl_FragCoord.xy);
    ivec2 size = textureSize(colortex3, 0);
    // Keep only the temporal reservoir between frames to avoid recursive spatial reuse.
    bounceHistory = texelFetch(colortex3, pixel, 0);
    receiverHistory = texelFetch(colortex4, pixel, 0);
    payloadHistory = texelFetch(colortex8, pixel, 0);
    indirectLight = vec4(0.0);
    noisyIndirectLight = vec4(0.0);
    if (receiverHistory.w <= 0.0) return;

    Surface receiver;
    if (!loadSurface(fullPixel(pixel, size), receiver)) return;
    uint rng = initRandom(pixel, 732447u);
    Reservoir reservoir = Reservoir(vec3(0.0), vec4(0.0), 0.0, 0.0, 0.0);
    reuseReservoir(reservoir, receiver, bounceHistory, payloadHistory, receiverHistory.w, rng);

#if GI_NEIGHBORS > 0
    float rotation = nextRandom(rng) * 6.28318530718;
    for (int i = 0; i < GI_NEIGHBORS; i++) {
        float angle = rotation + float(i) * 2.39996323;
        float radius = 1.6 + sqrt(float(i)) * 1.35;
        ivec2 neighbor = pixel + ivec2(round(vec2(cos(angle), sin(angle)) * radius));
        if (!insidePixel(neighbor, size)) continue;
        vec4 history = texelFetch(colortex4, neighbor, 0);
        if (history.w <= 0.0 || abs(history.z - receiverHistory.z) > 0.45 + history.z * 0.045
            || dot(receiver.normal, decodeNormal(history.xy)) < 0.89) continue;
        vec4 stored = texelFetch(colortex3, neighbor, 0);
        vec4 payload = texelFetch(colortex8, neighbor, 0);
        reuseReservoir(reservoir, receiver, stored, payload, min(history.w, 4.0), rng);
    }
#endif

    float weight = reservoirWeight(reservoir);
    vec3 indirect = vec3(0.0);
    if (weight > 0.0) {
        vec3 contribution;
        if (evaluateConnection(receiver, reservoir.position, reservoir.payload, contribution)
            && pathVisible(receiver, reservoir.position, payloadNormal(reservoir.payload))) {
            indirect = min(contribution * weight, vec3(3.0));
        }
    }
    noisyIndirectLight = vec4(indirect, 1.0);
    float accumulatedFrames = 1.0;
#if GI_HISTORY > 0
    ivec2 previousPixel;
    vec3 cameraDelta;
    float historyCount;
    if (historyPixel(receiver, size, previousPixel, cameraDelta, historyCount)) {
        vec4 previousLight = texelFetch(colortex7, previousPixel, 0);
        float motion = length(vec2(previousPixel - pixel));
        float maxFrames = mix(float(GI_HISTORY), 3.0, smoothstep(1.0, 6.0, motion));
        accumulatedFrames = min(previousLight.a + 1.0, maxFrames);
        indirect = mix(previousLight.rgb, indirect, 1.0 / accumulatedFrames);
    }
#endif
    indirectLight = vec4(indirect, accumulatedFrames);
}
