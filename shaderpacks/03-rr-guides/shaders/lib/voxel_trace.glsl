#include "/lib/voxel_grid.glsl"

layout(r32ui) uniform readonly uimage2D worldVoxels;
uniform int worldTime;
uniform float rainStrength;
const float RAY_BIAS = 0.035;

struct VoxelHit {
    vec3 position;
    vec3 normal;
    uint value;
};

uint loadVoxel(ivec3 cell) {
    if (!insideGrid(cell)) return 0u;
    return imageLoad(worldVoxels, voxelAddress(cell)).r;
}

vec3 voxelAlbedo(uint value) {
    uvec3 rgb = (uvec3(value) >> uvec3(16u, 8u, 0u)) & 255u;
    return fromSrgb(vec3(rgb) / 255.0);
}

vec3 voxelEmission(uint value) {
    return voxelAlbedo(value) * (float((value >> 27u) & 15u) * 0.24);
}

vec3 skyRadiance(vec3 direction, uint value) {
    float sky = float((value >> 24u) & 7u) / 7.0;
    float angle = 6.2831853 * (float(worldTime) - 6000.0) / 24000.0;
    float daylight = smoothstep(-0.12, 0.20, cos(angle));
    vec3 ambient = mix(vec3(0.012, 0.020, 0.040), vec3(0.21, 0.29, 0.42), daylight);
    return ambient * (sky * sky) * (0.45 + 0.55 * max(direction.y, 0.0))
        * (1.0 - rainStrength * 0.5);
}

bool traceVoxels(vec3 origin, vec3 direction, float reach, out VoxelHit hit) {
    vec3 start = gridCoordinate(origin);
    ivec3 cell = ivec3(floor(start));
    if (!insideGrid(cell)) return false;

    ivec3 stepDirection = ivec3(mix(vec3(-1.0), vec3(1.0),
        greaterThanEqual(direction, vec3(0.0))));
    vec3 inverseDirection = 1.0 / max(abs(direction), vec3(0.000001));
    vec3 fraction = fract(start);
    vec3 nextCrossing = mix(fraction, 1.0 - fraction,
        greaterThan(stepDirection, ivec3(0))) * inverseDirection;

    // The start cell is ignored since the raster surface can be inset into its block.
    for (int crossing = 0; crossing < 80; crossing++) {
        int axis = nextCrossing.x <= nextCrossing.y && nextCrossing.x <= nextCrossing.z
            ? 0 : (nextCrossing.y <= nextCrossing.z ? 1 : 2);
        float distance = nextCrossing[axis];
        if (distance >= reach) break;
        vec3 normal = vec3(0.0);
        normal[axis] = -float(stepDirection[axis]);
        cell[axis] += stepDirection[axis];
        nextCrossing[axis] += inverseDirection[axis];
        if (!insideGrid(cell)) break;

        // A ray grazing an edge must spend a non-zero interval inside the cell.
        if (min(min(nextCrossing.x, nextCrossing.y), nextCrossing.z) <= distance + 0.00001) continue;
        uint value = loadVoxel(cell);
        if (value != 0u) {
            hit = VoxelHit(origin + direction * distance, normal, value);
            return true;
        }
    }
    return false;
}

float encodeFace(vec3 normal) {
    vec3 components = abs(normal);
    if (components.x > 0.5) return normal.x > 0.0 ? 1.0 : 2.0;
    if (components.y > 0.5) return normal.y > 0.0 ? 3.0 : 4.0;
    return normal.z > 0.0 ? 5.0 : 6.0;
}

vec3 decodeFace(float code) {
    int face = int(code + 0.5) - 1;
    vec3 normal = vec3(0.0);
    normal[clamp(face / 2, 0, 2)] = face % 2 == 0 ? 1.0 : -1.0;
    return normal;
}
