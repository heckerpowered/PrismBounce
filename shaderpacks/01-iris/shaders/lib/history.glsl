#if GI_HISTORY > 0
uniform sampler2D colortex6;
uniform vec3 cameraPosition;
uniform vec3 previousCameraPosition;
uniform mat4 gbufferPreviousModelView;
uniform mat4 gbufferPreviousProjection;

bool historyPixel(Surface receiver, ivec2 size, out ivec2 bestPixel,
                  out vec3 cameraDelta, out float historyCount) {
    cameraDelta = cameraPosition - previousCameraPosition;
    if (frameCounter == 0 || dot(cameraDelta, cameraDelta) > 64.0) return false;
    vec4 previousView = gbufferPreviousModelView * vec4(receiver.position + cameraDelta, 1.0);
    vec2 previousUv;
    if (!projectUv(gbufferPreviousProjection * previousView, previousUv)) return false;

    vec2 historyPosition = previousUv * vec2(size) - 0.5;
    ivec2 corner = ivec2(floor(historyPosition));
    float tolerance = 0.11 + abs(previousView.z) * 0.012;
    float bestScore = 100.0;
    historyCount = 0.0;
    for (int y = 0; y < 2; y++) {
        for (int x = 0; x < 2; x++) {
            ivec2 neighbor = corner + ivec2(x, y);
            if (!insidePixel(neighbor, size)) continue;
            vec4 history = texelFetch(colortex6, neighbor, 0);
            float depthError = abs(history.z + previousView.z);
            if (history.w <= 0.0 || depthError > tolerance
                || dot(receiver.normal, decodeNormal(history.xy)) < 0.93) continue;
            vec2 pixelOffset = vec2(neighbor) - historyPosition;
            float score = depthError / tolerance + dot(pixelOffset, pixelOffset) * 0.35;
            if (score < bestScore) {
                bestScore = score;
                bestPixel = neighbor;
                historyCount = min(history.w, float(GI_HISTORY));
            }
        }
    }
    return historyCount > 0.0;
}
#endif
