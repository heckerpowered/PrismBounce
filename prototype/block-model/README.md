# PrismBounce real fixture geometry

Run with Python + Pillow using the cached game-client JAR and same material ID
JSON as the color atlas. ID zero is air.

    python -B bake_geometry.py <client.jar> <materials.json> model-geometry.bin
    python -B test_bake_geometry.py <client.jar>

Imports the sibling qa263-block-texture-atlas/bake_atlas.py for model
inheritance, blockstate variants, face bases, and sprite access.

Bakes original element extents, UV rectangles and rotations, cutout alpha,
variant rotations and multipart connections for torch families, standing and
hanging lanterns, plus supported slabs, stairs, walls and fences. Uses the
first weighted variant. UV lock on implicit-UV faces uses the final world
face; explicit rectangles retain their authored UVs. Original glass, fluids,
entities, PBR, arbitrary block entity models and emissive texture masks are
not implemented. All non-selected IDs continue to use the existing fallback.
The wall torch base can protrude slightly into its supporting neighbor in
vanilla; the bounded preview traversal clips that part instead of intersecting
it from an unrelated neighbor cell.

## Packed encoding (uint32 words, little endian)

- Words 0..1: material count, tile data word offset.
- Words 2+2*id and 3+2*id: the first triangle index and triangle count.
- Triangle data starts at word 2+2*materialCount. Seventeen words each:
  three XYZ vertices in cell-local units (9 floats), three UV pairs
  (6 floats), texture tile index (0 = absent), and flags (bit 0 = alpha cutout).
- Tiles are 16x16 row-major RGBA8, red in low byte.
- Model words can be concatenated after the voxel, cloud and optional color
  atlas data. Define MODEL_WORD(i) to read material[modelBase+i] and remove the
  standalone binding.

## DDA integration

For an occupied cell, call prismHasBlockModel before constructing a full voxel
hit. Available model geometry replaces that hit: use
prismIntersectBlockModel(id, rayOrigin - vec3(cell), rayDirection, cellEnter,
min(cellExit,rayLimit), hit). If that test misses, advance DDA and never
fall back to a solid cube for that cell. If it hits, use hit.normal and
hit.linearColor (if textured), and the shared world point calculated from
hit.t. Use the same function for primary, shadow and bounce rays, and supply
the same derived base color to the RR surface guide.

The loop accepts both sides for crossed chain planes; guard secondary rays
with the renderer's normal-based offset. Translucent transmission is separate
from this cutout mask. Any emissive authorship should apply on the model's
actual hit UV and authored region; do not make the whole fixture emit because
its block-state emission is nonzero.
