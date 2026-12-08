void main() {
    ivec2 tile = ivec2(gl_GlobalInvocationID.xy), size = imageSize(outputImage);
    uint rng = hash(uint(tile.x + tile.y * ((size.x + 4) / 5)) + 1u + camera.seed * 376067u);
    ivec2 pixel = 5 * tile + ivec2(sample01(rng) * 5., sample01(rng) * 5.);
    if (any(greaterThanEqual(pixel, size))) return;
    vec2 uv = 2. * (vec2(pixel) + vec2(sample01(rng), sample01(rng))) / vec2(size) - 1.;
    vec3 direction = normalize(camera.forwardAspect.xyz + camera.eyeFov.w *
        (uv.x * camera.forwardAspect.w * camera.right.xyz + uv.y * camera.up.xyz));
    Hit primary;
    if (!trace(camera.eyeFov.xyz, direction, 190., primary)) return;
    vec3 segmentOrigin = primary.point + primary.normal * .002;
    direction = cosineRay(primary.normal, rng);
    Hit secondary;
    if (!trace(segmentOrigin, direction, 190., secondary)) return;
    SharcParameters params = prismSharcParameters();
    if (!prismSharcEligible(params, secondary, segmentOrigin)) return;
    vec3 albedo = secondary.surface.albedo * .86;
    float a = sample01(rng); float b = sample01(rng); float c = sample01(rng);
    vec3 secondaryDirect = prismEstimateDiffuseDirect(secondary.point, secondary.normal, albedo, vec3(a, b, c));
    SharcState state;
    SharcInit(state);
    if (!SharcUpdateHit(params, state, SharcHitData(secondary.point, secondary.normal), secondaryDirect, 0.)) return;

    SharcSetThroughput(state, albedo);
    segmentOrigin = secondary.point + secondary.normal * .002;
    direction = cosineRay(secondary.normal, rng);
    Hit terminal;
    bool hit = trace(segmentOrigin, direction, 190., terminal);
    float distanceToEnd = hit ? distance(segmentOrigin, terminal.point) : fogFar;
    FogSegment air = fogBetween(segmentOrigin, direction, distanceToEnd, 0.);
    vec3 incident = air.addedRadiance;
    if (!hit) incident += air.transmittance * skyLight(segmentOrigin, direction, false) * camera.skyScale;
    else {
        float cosLight = max(0., dot(terminal.geometricNormal, -direction));
        if (cosLight > 0.) {
            float pBsdf = max(0., dot(direction, secondary.normal)) * .318309886;
            vec3 segment = terminal.point - secondary.point;
            float pLight = prismEmitterHitPdf(terminal.triangle, dot(segment, segment), cosLight);
            incident += air.transmittance * prismEmittedRadiance(terminal.id, terminal.uv) *
                prismEmitterPowerWeight(pBsdf, pLight);
        }
    }
    SharcUpdateMiss(params, state, incident);
    if (camera.seed <= 50u && ((camera.seed + rng) & 63u) == 0u)
        atomicAdd(sharcStats.counts[prismSharcFrameSlot()].z, 1u);
}
