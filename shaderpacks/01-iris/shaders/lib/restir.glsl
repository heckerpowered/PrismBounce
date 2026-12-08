#include "/lib/options.glsl"
#include "/lib/surface.glsl"

uniform int frameCounter;
const float INV_PI = 0.31830988618;
const float MIN_PATH = 0.13;
const float MAX_VIEW_DEPTH = 88.0;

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

float viewDepth(float depth) {
    float ndc = depth * 2.0 - 1.0;
    return -(gbufferProjectionInverse[2].z * ndc + gbufferProjectionInverse[3].z)
        / (gbufferProjectionInverse[2].w * ndc + gbufferProjectionInverse[3].w);
}

bool sampleDepthGap(vec3 viewPoint, out ivec2 pixel, out float gap) {
    vec2 uv;
    if (!projectUv(gbufferProjection * vec4(viewPoint, 1.0), uv)) return false;
    pixel = ivec2(uv * vec2(textureSize(depthtex1, 0)));
    float depth = texelFetch(depthtex1, pixel, 0).r;
    gap = depth >= 1.0 ? -10000.0 : -viewPoint.z - viewDepth(depth);
    return true;
}

bool findBounce(Surface receiver, vec3 direction, float jitter, out ivec2 hitPixel,
                out Surface hit) {
    vec3 origin = receiver.view + mat3(gbufferModelView) * receiver.normal * 0.035;
    vec3 ray = mat3(gbufferModelView) * direction;
    float lastDistance = 0.0;
    float lastGap = -1.0;
    for (int i = 0; i < GI_STEPS; i++) {
        float fraction = min(1.0, (float(i) + 0.7 + 0.6 * jitter) / float(GI_STEPS));
        float distance = mix(MIN_PATH, float(GI_DISTANCE), fraction * fraction);
        vec3 rayPoint = origin + ray * distance;
        float gap;
        if (!sampleDepthGap(rayPoint, hitPixel, gap)) return false;
        if (gap >= 0.0 && lastGap < 0.0) {
            float low = lastDistance;
            float high = distance;
            for (int refinement = 0; refinement < 5; refinement++) {
                float middle = (low + high) * 0.5;
                ivec2 middlePixel;
                float middleGap;
                if (!sampleDepthGap(origin + ray * middle, middlePixel, middleGap)) return false;
                if (middleGap < 0.0) low = middle;
                else high = middle;
            }
            rayPoint = origin + ray * high;
            if (!sampleDepthGap(rayPoint, hitPixel, gap)) return false;
            // Reject a depth discontinuity that the ray crossed on screen without hitting.
            float thickness = 0.12 + max(-rayPoint.z, 0.0) * 0.005;
            if (gap > thickness) return false;
            return loadSurface(hitPixel, hit)
                && length(hit.view - rayPoint) < thickness + 0.045;
        }
        lastGap = gap;
        lastDistance = distance;
    }
    return false;
}

vec3 bouncedRadiance(ivec2 pixel, Surface hit) {
    vec3 lit = fromSrgb(texelFetch(colortex0, pixel, 0).rgb);
    return (lit * 0.78 + hit.material.rgb * hit.emission) * hit.material.a;
}

float areaDensity(Surface receiver, Surface hit) {
    vec3 offset = hit.position - receiver.position;
    float distanceSquared = dot(offset, offset);
    if (distanceSquared < MIN_PATH * MIN_PATH
        || distanceSquared > float(GI_DISTANCE * GI_DISTANCE)) return 0.0;
    vec3 direction = offset * inversesqrt(distanceSquared);
    float cosReceiver = max(dot(receiver.normal, direction), 0.0);
    float cosHit = max(dot(hit.normal, -direction), 0.0);
    return cosReceiver * cosHit * INV_PI / distanceSquared;
}

bool reconnect(Surface receiver, vec3 position, out Surface hit, out vec3 contribution) {
    vec3 expectedView = (gbufferModelView * vec4(position, 1.0)).xyz;
    vec2 uv;
    if (!projectUv(gbufferProjection * vec4(expectedView, 1.0), uv)) return false;
    ivec2 pixel = ivec2(uv * vec2(textureSize(depthtex1, 0)));
    if (!loadSurface(pixel, hit)) return false;
    float tolerance = 0.055 + max(-expectedView.z, 0.0) * 0.0035;
    // Compare along the hit normal so neighboring texels on the same face can reconnect.
    vec3 shift = hit.position - position;
    if (abs(dot(hit.normal, shift)) > tolerance || length(shift) > tolerance * 2.5) return false;
    float density = areaDensity(receiver, hit);
    if (density <= 0.0) return false;
    contribution = bouncedRadiance(pixel, hit) * density;
    return true;
}

bool pathVisible(Surface receiver, Surface hit) {
    vec3 start = receiver.view + mat3(gbufferModelView) * receiver.normal * 0.04;
    vec3 end = hit.view + mat3(gbufferModelView) * hit.normal * 0.04;
    for (int i = 1; i <= 6; i++) {
        vec3 point = mix(start, end, float(i) / 7.0);
        ivec2 pixel;
        float gap;
        if (!sampleDepthGap(point, pixel, gap) || gap > 0.085 + abs(point.z) * 0.005) return false;
    }
    return true;
}

struct Reservoir {
    vec3 position;
    vec3 contribution;
    float weightSum;
    float count;
};

float targetValue(vec3 contribution) {
    return dot(contribution, vec3(0.2126, 0.7152, 0.0722));
}

void addCandidate(inout Reservoir reservoir, vec3 position, vec3 contribution,
                  float weight, float count, inout uint rng) {
    reservoir.count += count;
    if (weight <= 0.0) return;
    reservoir.weightSum += weight;
    if (nextRandom(rng) * reservoir.weightSum < weight) {
        reservoir.position = position;
        reservoir.contribution = contribution;
    }
}

float reservoirWeight(Reservoir reservoir) {
    float denominator = reservoir.count * targetValue(reservoir.contribution);
    return denominator > 0.0 ? min(reservoir.weightSum / denominator, 20000.0) : 0.0;
}

void reuseReservoir(inout Reservoir reservoir, Surface receiver, vec4 stored, float count,
                    inout uint rng) {
    if (count <= 0.0) return;
    if (stored.w <= 0.0) {
        reservoir.count += count;
        return;
    }
    Surface hit;
    vec3 contribution;
    if (reconnect(receiver, stored.xyz, hit, contribution)) {
        addCandidate(reservoir, hit.position, contribution,
            targetValue(contribution) * stored.w * count, count, rng);
    }
}
