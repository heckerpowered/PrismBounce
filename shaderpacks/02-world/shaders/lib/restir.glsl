#include "/lib/options.glsl"
#include "/lib/surface.glsl"
#include "/lib/voxel_trace.glsl"

uniform int frameCounter;
const float INV_PI = 0.31830988618;
const float MIN_PATH = 0.12;

uint hashBits(uint value) {
    value ^= value >> 16u;
    value *= 0x7feb352du;
    value ^= value >> 15u;
    value *= 0x846ca68bu;
    return value ^ (value >> 16u);
}

uint initRandom(ivec2 pixel, uint stream) {
    return hashBits(uint(pixel.x) + uint(pixel.y) * 65537u
        + uint(frameCounter) * 2654435761u + stream);
}

float nextRandom(inout uint rng) {
    rng = hashBits(rng + 0x9e3779b9u);
    return float(rng >> 8u) * (1.0 / 16777216.0);
}

vec3 sampleDiffuse(vec3 normal, inout uint rng) {
    float u = nextRandom(rng);
    float angle = nextRandom(rng) * 6.28318530718;
    vec3 up = abs(normal.y) < 0.99 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0);
    vec3 tangent = normalize(cross(up, normal));
    vec3 bitangent = cross(normal, tangent);
    return sqrt(u) * (cos(angle) * tangent + sin(angle) * bitangent)
        + sqrt(1.0 - u) * normal;
}

vec3 continuePath(VoxelHit hit, inout uint rng) {
    vec3 radiance = voxelEmission(hit.value);
    vec3 throughput = vec3(1.0);
    for (int bounce = 1; bounce < GI_BOUNCES; bounce++) {
        throughput *= voxelAlbedo(hit.value);
        vec3 direction = sampleDiffuse(hit.normal, rng);
        VoxelHit nextHit;
        if (!traceVoxels(hit.position + hit.normal * RAY_BIAS, direction,
                         float(GI_DISTANCE), nextHit)) {
            radiance += throughput * skyRadiance(direction, hit.value);
            break;
        }
        hit = nextHit;
        radiance += throughput * voxelEmission(hit.value);
    }
    return radiance;
}

float areaDensity(Surface receiver, vec3 position, vec3 normal) {
    vec3 offset = position - receiver.position;
    float distanceSquared = dot(offset, offset);
    if (distanceSquared < MIN_PATH * MIN_PATH
        || distanceSquared > float(GI_DISTANCE * GI_DISTANCE)) return 0.0;
    vec3 direction = offset * inversesqrt(distanceSquared);
    float cosReceiver = max(dot(receiver.normal, direction), 0.0);
    float cosHit = max(dot(normal, -direction), 0.0);
    return cosReceiver * cosHit * INV_PI / distanceSquared;
}

uint materialSignature(uint value) {
    return hashBits(value) >> 25u;
}

float encodeHit(VoxelHit hit) {
    // An exact integer in RGBA16F. Three low bits retain the face index.
    return float(materialSignature(hit.value) * 8u) + encodeFace(hit.normal);
}

vec3 payloadNormal(vec4 payload) {
    return decodeFace(mod(payload.w, 8.0));
}

bool evaluateConnection(Surface receiver, vec3 position, vec4 payload, out vec3 contribution) {
    if (payload.w < 1.0) return false;
    vec3 normal = payloadNormal(payload);
    vec3 gridPoint = gridCoordinate(position);
    // Previous samples refer to a face separating an occupied cell from empty space.
    uint value = loadVoxel(ivec3(floor(gridPoint - normal * RAY_BIAS)));
    if (value == 0u || materialSignature(value) != uint(payload.w) / 8u
        || loadVoxel(ivec3(floor(gridPoint + normal * RAY_BIAS))) != 0u) return false;
    float density = areaDensity(receiver, position, normal);
    if (density <= 0.0) return false;
    contribution = payload.rgb * density;
    return true;
}

bool pathVisible(Surface receiver, vec3 position, vec3 normal) {
    vec3 start = receiver.position + receiver.normal * RAY_BIAS;
    vec3 end = position + normal * RAY_BIAS;
    vec3 offset = end - start;
    float distance = length(offset);
    VoxelHit blocker;
    return distance >= MIN_PATH
        && !traceVoxels(start, offset / distance, distance, blocker);
}

struct Reservoir {
    vec3 position;
    vec4 payload;
    float selectedTarget;
    float weightSum;
    float count;
};

float targetValue(vec3 contribution) {
    return dot(contribution, vec3(0.2126, 0.7152, 0.0722));
}

void addCandidate(inout Reservoir reservoir, vec3 position, vec4 payload,
                  float target, float weight, float count, inout uint rng) {
    reservoir.count += count;
    if (weight <= 0.0) return;
    reservoir.weightSum += weight;
    if (nextRandom(rng) * reservoir.weightSum < weight) {
        reservoir.position = position;
        reservoir.payload = payload;
        reservoir.selectedTarget = target;
    }
}

float reservoirWeight(Reservoir reservoir) {
    float denominator = reservoir.count * reservoir.selectedTarget;
    return denominator > 0.0 ? min(reservoir.weightSum / denominator, 20000.0) : 0.0;
}

void reuseReservoir(inout Reservoir reservoir, Surface receiver, vec4 stored, vec4 payload,
                    float count, inout uint rng) {
    if (count <= 0.0) return;
    if (stored.w <= 0.0) {
        reservoir.count += count;
        return;
    }
    vec3 contribution;
    if (evaluateConnection(receiver, stored.xyz, payload, contribution)) {
        float target = targetValue(contribution);
        addCandidate(reservoir, stored.xyz, payload, target, target * stored.w * count, count, rng);
    }
}
