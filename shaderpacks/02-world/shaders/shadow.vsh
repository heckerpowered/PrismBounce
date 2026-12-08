#version 430 compatibility
#include "/lib/voxel_grid.glsl"

const int shadowMapResolution = 512;
const float shadowDistance = 64.0;
uniform int renderStage;
uniform mat4 shadowModelViewInverse;
uniform sampler2D gtexture;
in vec4 at_midBlock;
in vec4 mc_Entity;
in vec2 mc_midTexCoord;
layout(r32ui) uniform coherent uimage2D worldVoxels;

void main() {
    vec4 shadowView = gl_ModelViewMatrix * gl_Vertex;
    gl_Position = gl_ProjectionMatrix * shadowView;
    bool emitter = mc_Entity.x == 101.0;
    if (!emitter && (renderStage != MC_RENDER_STAGE_TERRAIN_SOLID
        && renderStage != MC_RENDER_STAGE_NONE)) return;

    vec3 vertex = (shadowModelViewInverse * shadowView).xyz;
    vec3 blockCenter = vertex + at_midBlock.xyz / 64.0;
    ivec3 cell = ivec3(floor(gridCoordinate(blockCenter)));
    if (!insideGrid(cell)) return;

    vec3 albedo = textureLod(gtexture, mc_midTexCoord, 0.0).rgb * gl_Color.rgb;
    uvec3 rgb = uvec3(round(clamp(albedo, 0.0, 1.0) * 255.0));
    float skyUv = (gl_TextureMatrix[1] * gl_MultiTexCoord1).y;
    uint sky = uint(round(clamp((skyUv - 0.03125) / 0.9375, 0.0, 1.0) * 7.0));
    uint light = emitter ? 15u : 0u;
    uint value = 0x80000000u | (light << 27u) | (sky << 24u)
        | (rgb.r << 16u) | (rgb.g << 8u) | rgb.b;
    imageAtomicMax(worldVoxels, voxelAddress(cell), value);
}
