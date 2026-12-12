// Storage descriptor numbers stay above the shared BVH/OMM/CLAS inputs.
layout(std430, set=0, binding=15) readonly buffer PrismSharcAddresses {
    uint64_t keys;
    uint64_t accumulation;
    uint64_t resolved;
    uint capacity;
} sharcCache;
layout(std430, set=0, binding=16) buffer PrismSharcCounters {
    uvec4 counts[];
} sharcStats;

SharcParameters prismSharcParameters() {
    SharcParameters p;
    // camera.eyeFov is in the stable coordinate space of the loaded native mesh.
    p.hashGridParameters = HashGridParameters(camera.eyeFov.xyz, 2., 32., 0.);
    p.hashGridData.capacity = sharcCache.capacity;
    p.hashGridData.hashEntriesBuffer = RWStructuredBuffer_uint64_t(sharcCache.keys);
    p.accumulationBuffer = RWStructuredBuffer_SharcAccumulationData(sharcCache.accumulation);
    p.resolvedBuffer = RWStructuredBuffer_SharcPackedData(sharcCache.resolved);
    p.radianceScale = 1000.;
    return p;
}
bool prismSharcEligible(SharcParameters p, Hit hit, vec3 incomingOrigin) {
    if (hit.triangle >= PRISM_MESH_WORD(2u) || hit.surface.alphaMode != 0 || any(greaterThan(prismEmittedRadiance(hit.id, hit.uv), vec3(0)))) return false;
    uint level = HashGridGetLevel(hit.point, p.hashGridParameters);
    return distance(incomingOrigin, hit.point) > 2. * HashGridGetVoxelSize(level, p.hashGridParameters);
}
uint prismSharcFrameSlot() {
    return min(camera.seed - 1u, 49u);
}
#if SHARC_QUERY
bool prismSharcQuery(Hit hit, vec3 incomingOrigin, uint rng, out vec3 radiance) {
    SharcParameters p = prismSharcParameters();
    if (!prismSharcEligible(p, hit, incomingOrigin)) return false;
    bool count = camera.seed <= 50u && ((camera.seed + rng) & 63u) == 0u;
    if (count) atomicAdd(sharcStats.counts[prismSharcFrameSlot()].y, 1u);
    if (!SharcGetCachedRadiance(p, SharcHitData(hit.point, hit.normal), radiance, false)) return false;
    if (count) atomicAdd(sharcStats.counts[prismSharcFrameSlot()].x, 1u);
    return true;
}
#endif
