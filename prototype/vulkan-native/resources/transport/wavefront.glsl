// A job ID is its pixel in the current strip. At most one continuation is
// produced per job. Sorting moves IDs, never the path or its random stream.
layout(std430, set = 0, binding = 14) buffer WavefrontStorage {
    uint wave[];
};
// Header words: first row, pending count, sorted count, bounce, dispatches,
// material boundaries, work allocation heads, histogram and scatter cursors.
const int WAVE_FIRST_ROW = 0, WAVE_PENDING_COUNT = 1, WAVE_SORTED_COUNT = 2, WAVE_BOUNCE = 3;
const uint ALL_DISPATCH = 4u, MATERIAL_DISPATCH = 8u, RANGE = 20u;
const uint NEXT_TRACE = 24u, NEXT_MATERIAL = 25u, HISTOGRAM = 32u, CURSOR = 64u;
const uint PENDING = WAVE_HEADER, SORTED = PENDING + WAVE_CAPACITY;
const uint STATES = SORTED + WAVE_CAPACITY;
const uint RESULT = 8u, FIRST_HIT = 11u, SECOND_HIT = 15u;
// A nonnegative density can never encode this NaN. Inactive slots reuse the
// ray origin for the reprojected color and direction.x for its uncertainty.
const uint SKIPPED_PATH = 0xffffffffu;
uint waveAddress(uint job) {
    return STATES + job * WAVE_STRIDE;
}

uint waveJob(ivec2 p) {
    return uint(p.x) + (uint(p.y) - wave[WAVE_FIRST_ROW]) * uint(imageSize(outputImage).x);
}

ivec2 wavePixel(uint job) {
    uint width = uint(imageSize(outputImage).x);
    return ivec2(job % width, job / width + wave[WAVE_FIRST_ROW]);
}

vec3 readVector(uint at) {
    return uintBitsToFloat(uvec3(wave[at], wave[at + 1u], wave[at + 2u]));
}

void writeVector(uint at, vec3 value) {
    uvec3 v = floatBitsToUint(value);
    wave[at] = v.x;
    wave[at + 1u] = v.y;
    wave[at + 2u] = v.z;
}

void saveRay(uint at, PathState state) {
    writeVector(at, state.origin);
    wave[at + 3u] = floatBitsToUint(state.prevBsdf);
    writeVector(at + 4u, state.direction);
    wave[at + 19u] = floatBitsToUint(state.cone.diameter);
    wave[at + 20u] = floatBitsToUint(state.cone.spread);
#ifdef PRISM_HALF
    // Geometric coordinates, PDFs, cone and the accumulated estimate stay FP32.
    wave[at + 7u] = encodeNormal(state.prevNormal);
    vec4 beta = clamp(state.throughput.beta, vec4(0), vec4(65504));
    wave[at + 21u] = packHalf2x16(beta.xy);
    wave[at + 22u] = packHalf2x16(beta.zw);
#else
    wave[at + 7u] = floatBitsToUint(state.prevNormal.x);
    for (uint k = 0u; k < 4u; k++)
        wave[at + 21u + k] = floatBitsToUint(state.throughput.beta[k]);
    wave[at + 25u] = floatBitsToUint(state.prevNormal.y);
    wave[at + 26u] = floatBitsToUint(state.prevNormal.z);
#endif
}

PathState loadRay(uint at, uint stream) {
    PathWeight weight = initialWeight(stream);
#ifdef PRISM_HALF
    vec3 n = decodeNormal(wave[at + 7u]);
    weight.beta = vec4(unpackHalf2x16(wave[at + 21u]), unpackHalf2x16(wave[at + 22u]));
#else
    vec3 n = uintBitsToFloat(uvec3(wave[at + 7u], wave[at + 25u], wave[at + 26u]));
    for (uint k = 0u; k < 4u; k++)
        weight.beta[k] = uintBitsToFloat(wave[at + 21u + k]);
#endif
    RayCone cone = RayCone(uintBitsToFloat(wave[at + 19u]), uintBitsToFloat(wave[at + 20u]));
    return PathState(readVector(at), readVector(at + 4u), n, uintBitsToFloat(wave[at + 3u]), cone, weight,
                     readVector(at + RESULT), vec3(0), vec3(0), uvec4(0), 1.);
}

// Native mesh hits need only a primitive ID and barycentrics. Far-field hits
// have no primitive, so store their normal, local height and distance.
void saveHit(uint at, vec3 origin, Hit h) {
    wave[at] = h.triangle + 1u;
    if (h.id == 0xffffffffu) {
        wave[at + 1u] = encodeNormal(h.normal);
        wave[at + 2u] = floatBitsToUint(h.bary.x);
        wave[at + 3u] = floatBitsToUint(distance(origin, h.point));
    } else {
        wave[at + 1u] = floatBitsToUint(h.bary.x);
        wave[at + 2u] = floatBitsToUint(h.bary.y);
    }
}

Hit loadHit(uint at, vec3 origin, vec3 direction) {
    uint key = wave[at];
    if (key != 0xffffffffu)
        return decodeTriangle(key - 1u, uintBitsToFloat(uvec2(wave[at + 1u], wave[at + 2u])), direction);
    vec3 point = origin + direction * uintBitsToFloat(wave[at + 3u]);
    vec3 n = decodeNormal(wave[at + 1u]);
    vec3 albedo = farAlbedo(uintBitsToFloat(wave[at + 2u]));
    return Hit(point, n, PrismMaterialSample(albedo, 1., 0, 0u, 0u), 0xffffffffu, 0xfffffffeu, vec2(0), n,
               vec2(0));
}

Budget waveBudget(CameraRay pinhole) {
#ifdef PRISM_ADAPTIVE
    uint at = waveAddress(waveJob(pinhole.pixel));
    if (wave[at + 3u] == SKIPPED_PATH)
        return Budget(false, true, readVector(at), uintBitsToFloat(wave[at + 4u]), wave[at + 5u], vec3(0),
                      vec3(0));
#endif
    // Refresh decisions belong to the producer. A raygen consumer can round
    // projection or network math differently from the compute shader.
    Budget budget = pixelBudget(pinhole);
    budget.shade = true;
    return budget;
}

CameraRay waveCamera(CameraRay pinhole, out float correction) {
#ifdef PRISM_AREA
    uint at = waveAddress(waveJob(pinhole.pixel)) + WAVE_STRIDE - 3u;
    correction = uintBitsToFloat(wave[at + 2u]);
    vec3 origin, direction;
    lensSegment(pinhole.pixel, unitSquare16(wave[at]), unitSquare16(wave[at + 1u]), origin, direction);
    // Use the exact hit that spawned the queue item. A second trace in
    // raygen could resolve a grazing edge differently from compute.
    uint primary = at - 4u;
    Hit h;
    bool found = wave[primary] != 0u;
    if (found) h = loadHit(primary, origin, direction);
    return cameraHit(pinhole.pixel, origin, direction, found, h);
#else
    correction = 1.;
    return pinhole;
#endif
}

PathCandidate queuedLeg(CameraRay ray, SurfaceBsdf b, uvec2 seeds) {
    vec3 p = surfaceOrigin(ray.surface);
    vec3 wi = continuationSample(p, b, unitSquare16(seeds.x));
    uint at = waveAddress(waveJob(ray.pixel));
    PathCandidate leg =
        PathCandidate(seeds, readVector(at + RESULT), wi, vec3(0), vec3(0), continuationPdf(p, b, wi),
                      wave[at + FIRST_HIT], vec2(0), vec3(-1), false);
    if (leg.triangle != 0u) {
        Hit h = loadHit(at + FIRST_HIT, p, wi);
        leg.endpoint = h.point;
        leg.normal = h.normal;
        leg.bary = h.bary;
#if defined(PRISM_GI) && !defined(PRISM_SPECTRAL)
        if (!opticalBoundary(h))
            leg.incident =
                reflectedIncident(leg.value, readVector(at + WAVE_PREFIX), readVector(at + WAVE_PREFIX + 3u));
#endif
    }
    return leg;
}

#ifndef PRISM_SER
uint directionBin(vec3 d) {
#ifdef PRISM_RAY_SORT
    vec3 v = abs(d);
    uint major = v.x >= max(v.y, v.z) ? 0u : v.y >= v.z ? 1u : 2u;
    return 8u * major + uint(d.x < 0.) + 2u * uint(d.y < 0.) + 4u * uint(d.z < 0.);
#else
    return 0u;
#endif
}

uint materialBin(Hit h) {
#ifdef PRISM_SPECIALIZE
    if (h.id != 0xffffffffu && !opticalBoundary(h) && !hasPbr(h.id) &&
        PRISM_EMITTER_WORD(11u + 4u * h.id) == 0u)
        return materialRoughness(h.id) == 0. ? 1u : 2u;
#endif
    return 0u;
}

#ifdef PRISM_SUBGROUP_QUEUE
// A bit ballot partitions a subgroup without requiring vendor-specific
// partitioned subgroup operations. There are 24 ray bins or 3 material bins.
uvec4 sameBucket(uvec4 live, uint bucket) {
#if defined(PASS_WAVE_TRACE) || !defined(PRISM_RAY_SORT)
    const uint limit = 4u;
#else
    const uint limit = 32u;
#endif
    for (uint bit = 1u; bit < limit; bit <<= 1u) {
        bool one = (bucket & bit) != 0u;
        uvec4 setBits = subgroupBallot(one);
        live &= one ? setBits : ~setBits;
    }
    return live;
}
#endif

// All 64 invocations enter the allocation block together, including misses,
// skipped pixels and the final partial batch. The leader branch must merge
// before broadcasting, even without subgroup uniform control flow support.
void enqueue(uint job, uint bucket, bool ready) {
#ifdef PRISM_SUBGROUP_QUEUE
    uvec4 live = subgroupBallot(ready);
    uint size = subgroupBallotBitCount(live), base = 0u;
    if (subgroupElect() && size != 0u) base = atomicAdd(wave[WAVE_PENDING_COUNT], size);
    uint slot = subgroupBroadcastFirst(base) + subgroupBallotExclusiveBitCount(live);
    uvec4 peers = sameBucket(live, bucket);
    if (!ready) return;
    if (gl_SubgroupInvocationID == subgroupBallotFindLSB(peers))
        atomicAdd(wave[HISTOGRAM + bucket], subgroupBallotBitCount(peers));
#else
    if (!ready) return;
    uint slot = atomicAdd(wave[WAVE_PENDING_COUNT], 1u);
    atomicAdd(wave[HISTOGRAM + bucket], 1u);
#endif
    wave[PENDING + slot] = job | (bucket << 27u);
}

bool startPath(ivec2 p, uint job, out uint bucket) {
    bucket = 0u;
    CameraRay pinhole = visibleRay(p);
    uint at = waveAddress(job), stream = primaryStream(p);
#ifdef PRISM_ADAPTIVE
    Budget budget = pixelBudget(pinhole);
    if (!budget.shade) {
        wave[at + 3u] = SKIPPED_PATH;
        writeVector(at, budget.previous);
        wave[at + 4u] = floatBitsToUint(budget.uncertainty);
        wave[at + 5u] = budget.age;
        return false;
    }
    // Misses and terminated paths never reach saveRay.
    wave[at + 3u] = 0u;
#endif
    float correction;
    uvec2 coordinates;
    CameraRay ray = resampleCamera(pinhole, hash(stream ^ 0x6f323b4u), correction, coordinates);
#ifdef PRISM_AREA
    uint primary = at + WAVE_STRIDE - 7u;
    if (ray.hit)
        saveHit(primary, ray.origin, ray.surface);
    else
        wave[primary] = 0u;
    wave[at + WAVE_STRIDE - 3u] = coordinates.x;
    wave[at + WAVE_STRIDE - 2u] = coordinates.y;
    wave[at + WAVE_STRIDE - 1u] = floatBitsToUint(correction);
#endif
    if (!ray.hit || independentReceiver(ray)) return false;
    writeVector(at + RESULT, vec3(0));
    wave[at + FIRST_HIT] = 0u;
    Hit h = ray.surface;
    vec3 origin = surfaceOrigin(h);
    RayCone cone = cameraCone();
    advanceCone(cone, distance(h.point, ray.origin));
    SurfaceBsdf b = surfaceBsdf(h, ray.direction, cone);
    uvec2 seeds = legSeeds(indirectSeed(stream));
    vec3 wi = continuationSample(origin, b, unitSquare16(seeds.x));
    float pdf = continuationPdf(origin, b, wi);
    if (pdf <= 1.e-9 || dot(wi, b.n) <= 0.) return false;
    saveRay(at, initialPath(ray, b, seeds, wi, pdf));
    bucket = directionBin(wi);
    return true;
}

void startWave() {
    ivec2 p = ivec2(gl_GlobalInvocationID.xy) + ivec2(0, wave[WAVE_FIRST_ROW]);
    uint job = waveJob(p), bucket = 0u;
    bool ready = false;
    if (all(lessThan(p, imageSize(outputImage)))) ready = startPath(p, job, bucket);
    enqueue(job, bucket, ready);
}

void writeDispatch(uint at, uint count) {
    wave[at] = min(WAVE_GROUPS, (count + 63u) / 64u);
    wave[at + 1u] = 1u;
    wave[at + 2u] = 1u;
}

void waveOffsets() {
    // Freeze this batch before the next stage starts filling the pending queue.
    wave[WAVE_SORTED_COUNT] = wave[WAVE_PENDING_COUNT];
    wave[WAVE_PENDING_COUNT] = 0u;
    writeDispatch(ALL_DISPATCH, wave[WAVE_SORTED_COUNT]);
    uint start = 0u;
#ifdef PASS_WAVE_RAY_OFFSETS
    wave[WAVE_BOUNCE]++;
    wave[NEXT_TRACE] = 64u * wave[ALL_DISPATCH];
    const uint buckets = 24u;
#else
    const uint buckets = 3u;
#endif
    for (uint i = 0u; i < buckets; i++) {
        uint size = wave[HISTOGRAM + i];
        wave[CURSOR + i] = start;
        wave[HISTOGRAM + i] = 0u;
#ifdef PASS_WAVE_MATERIAL_OFFSETS
        wave[RANGE + i] = start;
        uint dispatch = MATERIAL_DISPATCH + 3u * i;
        writeDispatch(dispatch, size);
        wave[NEXT_MATERIAL + i] = start + 64u * wave[dispatch];
#endif
        start += size;
    }
#ifdef PASS_WAVE_MATERIAL_OFFSETS
    wave[RANGE + 3u] = start;
#endif
}

// Every group starts with one contiguous batch. The offset pass places
// each queue's head after those initial assignments. Once all groups have
// one batch, any group can claim the next 64 jobs. A claim never waits for
// a producer. The final group can overshoot by at most 64 * WAVE_GROUPS
// entries, well below wraparound even at the 27-bit capacity limit.
uint batchStart() {
    return gl_WorkGroupID.x * 64u;
}

uint batchStride() {
    return gl_NumWorkGroups.x * 64u;
}
#ifdef PRISM_PERSISTENT_THREADS
shared uint claimedStart;
#endif
uint nextBatch(uint start, uint count, uint head) {
#ifdef PRISM_PERSISTENT_THREADS
    if (count <= batchStride()) return 0xffffffffu;
    // All lanes must finish reading the last claim before lane zero replaces
    // it. The second barrier broadcasts one loop decision to the whole group.
    barrier();
    if (gl_LocalInvocationIndex == 0u) claimedStart = atomicAdd(wave[head], 64u);
    barrier();
    return claimedStart;
#else
    return start + batchStride();
#endif
}
// Scatter has fixed cost per ID and stays strided.
void scatterWave() {
    uint end = wave[WAVE_SORTED_COUNT];
    for (uint start = batchStart(); start < end; start += batchStride()) {
        uint i = start + gl_LocalInvocationIndex;
        bool ready = i < end;
        uint item = ready ? wave[PENDING + i] : 0u;
        uint bucket = item >> 27u;
#ifdef PRISM_SUBGROUP_QUEUE
        uvec4 peers = sameBucket(subgroupBallot(ready), bucket);
        uint leader = ready ? subgroupBallotFindLSB(peers) : gl_SubgroupInvocationID;
        uint base = 0u;
        if (ready && gl_SubgroupInvocationID == leader)
            base = atomicAdd(wave[CURSOR + bucket], subgroupBallotBitCount(peers));
        uint dst = subgroupShuffle(base, leader) + subgroupBallotExclusiveBitCount(peers);
#else
        uint dst = ready ? atomicAdd(wave[CURSOR + bucket], 1u) : 0u;
#endif
        if (ready) wave[SORTED + dst] = item & 0x07ffffffu;
    }
}

uint traceJob(uint job) {
    uint stateOffset = waveAddress(job);
    vec3 origin = readVector(stateOffset), direction = readVector(stateOffset + 4u);
    uint hitAddress = stateOffset + (wave[WAVE_BOUNCE] == 1u ? FIRST_HIT : SECOND_HIT);
    Hit hit;
    bool found = wave[WAVE_BOUNCE] == 1u ? firstIntersection(wavePixel(job), origin, direction, hit)
                                         : trace(origin, direction, sceneRayLimit(origin), hit);
    if (found)
        saveHit(hitAddress, origin, hit);
    else
        wave[hitAddress] = 0u;
    return found ? materialBin(hit) : 0u;
}

void traceWave() {
    uint end = wave[WAVE_SORTED_COUNT];
    for (uint start = batchStart(); start < end; start = nextBatch(start, end, NEXT_TRACE)) {
        uint queueIndex = start + gl_LocalInvocationIndex, job = 0u, bucket = 0u;
        if (queueIndex < end) {
            job = wave[SORTED + queueIndex];
            bucket = traceJob(job);
        }
        // Inactive lanes still participate in the subgroup ballot.
        enqueue(job, bucket, queueIndex < end);
    }
}

bool shadeJob(uint job, int depth, out uint directionBucket) {
    uint stateOffset = waveAddress(job);
    ivec2 p = wavePixel(job);
    uint seed = legSeeds(indirectSeed(primaryStream(p))).y;
    PathState state = loadRay(stateOffset, seed);
    uint hitAddress = stateOffset + (depth == 1 ? FIRST_HIT : SECOND_HIT);
    Hit hit;
    bool found = wave[hitAddress] != 0u;
    if (found) hit = loadHit(hitAddress, state.origin, state.direction);
    CameraRay ray = CameraRay(p, state.direction, found, hit, 0., state.origin);
#if defined(PRISM_MEDIA) && defined(PASS_WAVE_GENERAL)
    // Only air-side paths enter the compact queue. Keep the medium stack
    // local for the entire suffix once a path encounters its first interface.
    if (found && opticalBoundary(hit)) {
        PathState tail = traceFrom(ray, false, seed, seed, 0x86fa14b3u, depth, state.prevNormal,
                                   state.prevBsdf, state.cone, state.throughput);
        writeVector(stateOffset + RESULT, state.radiance + tail.radiance);
        directionBucket = 0u;
        return false;
    }
#endif
    bool continuePath = shadeSegment(state, ray, false, seed, sobolPoint(seed), 0x86fa14b3u, depth);
    writeVector(stateOffset + RESULT, state.radiance);
#if defined(PRISM_GI) && !defined(PRISM_SPECTRAL)
    if (depth == 1 && found) {
        writeVector(stateOffset + WAVE_PREFIX, state.segmentRadiance);
        writeVector(stateOffset + WAVE_PREFIX + 3u, state.segmentWeight);
    }
#endif
    directionBucket = 0u;
    if (continuePath) {
        saveRay(stateOffset, state);
        directionBucket = directionBin(state.direction);
    }
    return continuePath;
}

void shadeWave() {
#ifdef PASS_WAVE_LAMBERT
    const uint bucket = 1u;
#elif defined(PASS_WAVE_ROUGH)
    const uint bucket = 2u;
#else
    const uint bucket = 0u;
#endif
    int depth = int(wave[WAVE_BOUNCE]);
    uint first = wave[RANGE + bucket], end = wave[RANGE + bucket + 1u];
    for (uint start = first + batchStart(); start < end;
         start = nextBatch(start, end - first, NEXT_MATERIAL + bucket)) {
        uint queueIndex = start + gl_LocalInvocationIndex, job = 0u, directionBucket = 0u;
        bool continuePath = false;
        if (queueIndex < end) {
            job = wave[SORTED + queueIndex];
            continuePath = shadeJob(job, depth, directionBucket);
        }
        if (depth < PRISM_MAX_BOUNCES) enqueue(job, directionBucket, continuePath);
    }
}
#endif
