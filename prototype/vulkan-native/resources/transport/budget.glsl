// Online 6-8-1 error predictor. Weights are read-only during rendering.
// The training dispatch applies accumulated fixed-point gradients afterwards.
const uint MODEL = 0u, GRADS = 64u, TRAIN_COUNT = 128u;
struct Budget {
    bool shade, valid;
    vec3 previous;
    float uncertainty;
    uint age;
    vec3 historyFeatures;
    vec3 surfaceFeatures;
};
float feature(Budget inputs, uint i) {
    if (i == 6u) return 1.;
    return i < 3u ? inputs.historyFeatures[i] : inputs.surfaceFeatures[i - 3u];
}

float modelWeight(uint i) {
    return uintBitsToFloat(spatial[MODEL + i]);
}

float predict(Budget inputs, out float hidden[8]) {
    float outputValue = 0.;
    for (uint j = 0u; j < 8u; j++) {
        float activation = 0.;
        for (uint i = 0u; i < 7u; i++)
            activation += modelWeight(7u * j + i) * feature(inputs, i);
        hidden[j] = tanh(activation);
        outputValue += modelWeight(56u + j) * hidden[j];
    }
    return 1. / (1. + exp(-clamp(outputValue, -12., 12.)));
}

void gradient(uint index, float value) {
    int fixedPoint = int(round(1024. * clamp(value, -1., 1.)));
    atomicAdd(spatial[GRADS + index], uint(fixedPoint));
}

void learn(Budget inputs, float cost) {
#ifdef PRISM_NEURAL
    float hidden[8];
    float error = predict(inputs, hidden) - cost;
    for (uint j = 0u; j < 8u; j++) {
        gradient(56u + j, error * hidden[j]);
        float back = error * modelWeight(56u + j) * (1. - hidden[j] * hidden[j]);
        for (uint i = 0u; i < 7u; i++)
            gradient(7u * j + i, back * feature(inputs, i));
    }
    atomicAdd(spatial[TRAIN_COUNT], 1u);
#endif
}
#ifdef PASS_TRAIN
void trainPass() {
    uint i = gl_LocalInvocationIndex;
    uint count = spatial[TRAIN_COUNT];
    float delta = float(int(spatial[GRADS + i])) / (1024. * max(1., float(count)));
    spatial[MODEL + i] = floatBitsToUint(clamp(modelWeight(i) - .075 * delta, -4., 4.));
    spatial[GRADS + i] = 0u;
    memoryBarrierBuffer();
    barrier();
    if (i == 0u) spatial[TRAIN_COUNT] = 0u;
}
#endif

uint colorHistoryKey(CameraRay ray) {
    if (!ray.hit) return 0u;
    if (ray.surface.id == 0xffffffffu) return 0x40000000u | (encodeNormal(ray.surface.normal) & 0x3fffffffu);
    // The same two-sided primitive can be seen from either side.
    bool back = dot(ray.surface.normal, ray.surface.geometricNormal) < 0.;
    return surfaceKey(ray) | (back ? 0x80000000u : 0u);
}

Budget pixelBudget(CameraRay ray) {
    Budget state = Budget(true, false, vec3(0), 1., 0u, vec3(0), vec3(0));
#if defined(PRISM_ADAPTIVE) || defined(PRISM_NEURAL)
    if (independentReceiver(ray)) return state;
    ivec2 previousPixel;
    float viewDepth;
    if (!reproject(ray, previousPixel, viewDepth)) return state;
    // Planes 2 and 3 alternate. Read the other bank before writing this frame.
    uvec4 record = pixels[pixelPlane(3 - writeBank(), previousPixel)];
    if (record.x != colorHistoryKey(ray) ||
        (ray.hit && abs(uintBitsToFloat(record.y) - viewDepth) > max(.05, .02 * viewDepth)))
        return state;

    state.previous = vec3(unpackHalf2x16(record.z), unpackHalf2x16(record.w).x);
    state.uncertainty = float((record.w >> 16u) & 255u) / 255.;
    state.age = record.w >> 24u;
    state.valid = true;

    float temporalGradient = 0.;
#ifdef PRISM_GRADIENT
    temporalGradient = uintBitsToFloat(historyRecords[destination(ray.pixel) + GRADIENT_SLOT].z);
#endif
    float motionMagnitude = min(1., length(vec2(previousPixel - ray.pixel)) * .05);
    float previousEnergy = pathTarget(state.previous);
    state.historyFeatures = vec3(temporalGradient, motionMagnitude, state.uncertainty);
    state.surfaceFeatures = vec3(previousEnergy / (previousEnergy + .25), viewDepth / (viewDepth + 25.),
                                 ray.hit ? materialRoughness(ray.surface.id) : 0.);
#ifdef PRISM_ADAPTIVE
    float refreshProbability = .1 + .75 * state.uncertainty;
#ifdef PRISM_NEURAL
    float hidden[8];
    refreshProbability = mix(refreshProbability, predict(state, hidden), .7);
#endif
    // Disocclusions, representatives and abrupt lighting changes always refresh.
    refreshProbability = clamp(max(refreshProbability, max(2. * temporalGradient, motionMagnitude)), .1, 1.);
    state.shade =
        state.age >= MAX_REUSE_FRAMES || tileLeader(ray.pixel) || blueRank(ray.pixel) < refreshProbability;
#endif
#endif
    return state;
}

void storeColor(CameraRay ray, Budget state, vec3 value) {
#if defined(PRISM_ADAPTIVE) || defined(PRISM_NEURAL)
    float error = state.uncertainty;
    if (state.valid && state.shade) {
        float residual =
            pathTarget(abs(value - state.previous)) / (.025 + pathTarget(value) + pathTarget(state.previous));
        residual = clamp(residual, 0., 1.);
        error = mix(error, residual, .25);
        if ((hash(frameAddress(ray.pixel) ^ camera.seed) & 15u) == 0u) learn(state, residual);
    }
    float depth = ray.hit ? dot(ray.surface.point - ray.origin, camera.forwardAspect.xyz) : 0.;
    value = clamp(value, vec3(0), vec3(65504));

    // The upper two bytes of the last word hold age and quantized uncertainty.
    uint age = state.shade ? 0u : min(255u, state.age + 1u);
    uint packedAgeAndError = (age << 24u) | (uint(round(255. * clamp(error, 0., 1.))) << 16u);
    pixels[pixelPlane(2 + writeBank(), ray.pixel)] =
        uvec4(colorHistoryKey(ray), floatBitsToUint(depth), packHalf2x16(value.rg),
              packHalf2x16(vec2(value.b, 0.)) | packedAgeAndError);
#endif
}
