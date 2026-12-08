# PrismBounce block color atlas proof

Generate the lookup with the same cached game JAR as the test client:

    python -B bake_atlas.py <client.jar> <materials.json> <atlas.bin>

The input is a dense JSON string list, beginning at material ID 0 (null or
minecraft:air). Optional properties go inside brackets, e.g.
minecraft:oak_log[axis=x]. The tool selects an applicable blockstate model,
resolves model inheritance and sprite references, applies the six cube faces,
and composites tinted grass overlay faces. Random weighted variants use their
first entry. Grass, foliage, and water use fixed prototype tints rather than
biome sampling. Vertical texture strips use frame 0. Partial/multipart geometry
is not baked; for such blocks the prototype tries one direct/particle texture.
Status "cube" means only that all six cube face color tiles were resolved.
Transparency, emissive/normal/specular maps, material variation and true
non-cube hit geometry are not implemented here.

atlas.bin consists of little-endian uint32 words:

  0: material count
  1 + 6*id + side: tile index; sides +X,-X,+Y,-Y,+Z,-Z
  1 + 6*count + 256*tile + 16*y + x: RGBA8 (R = low byte)

ID zero is reserved for air. Tile zero is reserved for missing face colors,
so fall back to the renderer's existing linear color. Appending the entire
file to the existing terrain SSBO needs no new descriptor: remove the
standalone BlockAtlas declaration in prism-block-atlas.glsl and define
ATLAS(i) as material[atlasBase + i], with atlasBase after the cloud payload.
Call blockAlbedo with the voxel's lower 24-bit material ID; the top byte
remains block emission plus 1. Sample color at the true hit point before
offsetting the ray origin, and use the sampled value both for path throughput
and for RR diffuse albedo output to keep guide data consistent.

Test using:

    python -B test_bake_atlas.py <client.jar>

No runtime asset redistribution is needed: the tool consumes locally
installed assets and writes a derived lookup for development use.
