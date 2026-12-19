# Vanilla PBR material library for Minecraft Java 26.3

The library contains 3,962 records covering 3,322 source textures and 640 armor trim color variants.
Each record supplies three data maps. Minecraft captures still provide the base color, alpha, and biome tint.

| Vanilla directory | Source textures | Material treatment |
| --- | ---: | --- |
| `block` | 1,300 | Separates rock from ore, bark from end grain, bare copper from patina, and lamp housings from emitters |
| `item` | 831 | Distinguishes containers from their contents, handles from tool bodies, and similar parts |
| `entity` | 743 | Covers skin, fur, cloth, shells, equipment, and other surfaces |
| `trims` | 40 | Keeps the templates and generates 16 palette variants per template |
| `painting`, `map` | 52, 42 | Canvas and paper |
| `particle`, `environment` | 300, 14 | Droplets, snow, flames, and other effects |

## Load the library

Use a native client build that includes the PBR loader. Name the generated ZIP `materials.pbr.zip` and place it next to `scene.properties`, or point to a shared copy with `-Dprism.pbr=/path/to/PrismBounce-PBR-26.3.zip`. An explicit path takes precedence.

For a ZIP in the scene directory, launch with these JVM options.

```text
-Dprism.native.scene=/path/to/scene.properties -Dprism.transport=unified -Dprism.restir=combined
```

You can also select `wavefront`. The PrismBounce scene loader reads the archive directly, without Iris or a rasterization prepass. You can reuse `geometry.pbm`, `materials.mtl`, the light data, and the hardware traversal indices. Without the library, the renderer keeps the original diffuse path. Check `PRISM_PBR` in the startup log for the number of matched materials.

### Update emitter masks

To change which regions emit light, regenerate PBE1 separately using the original metadata and mesh. Run the following from the repository root and write to a new file to preserve the original scene.

```sh
mkdir -p new-scene
python3 -B prototype/native-emission/pack_emitters.py \
  --mesh scene/geometry.pbm --materials scene/materials.mtl \
  --metadata capture/geometry.materials.json --pbr scene/materials.pbr.zip \
  --output new-scene/emission.pbe
```

Manual `--overrides` take precedence, including explicit overrides that disable emission.
A mask marks pixels that *can* emit. The corresponding block state must also emit light.
Intensity equals the state's light level divided by 15 and multiplied by `--fallback-strength`.
The packer decodes color from the original texture into linear space and applies the captured layer's alpha rules.

Replacing the ZIP alone leaves the packed PBE1 unchanged. This keeps camera hits, area light sampling, and reverse probability calculations consistent about which surfaces emit light.

## Channels and tuning

`materials.tsv` lists the base material, overlays, emission mask, first-frame dimensions, and binding information by texture ID.
`profiles.tsv` lists parameter values for each base material and overlay. Export the library again after changing a recipe.

`tiles` counts frame cells across the entire image. `meanRoughness`, `metalFraction`, `emissiveFraction`, and `meanF0R/G/B` are image-wide statistics weighted by source pixel alpha. Animation frame durations do not affect the weights. Fully transparent images have blank statistics. For example, gold ore has a nonmetallic stone base, and `metalFraction` gives the share covered by metal.

Each ID has three linear PNG data maps with the same dimensions, frame layout, and UVs as the source. For `minecraft:block/gold_ore`, the paths are relative to the library root.

| File | R | G | B |
| --- | --- | --- | --- |
| `normal/block/gold_ore.png` | Tangent-space X | Tangent-space Y | Tangent-space Z |
| `surface/block/gold_ore.png` | Perceptual roughness | Metallic fraction | Potential emission mask |
| `f0/block/gold_ore.png` | Normal-incidence reflectance, red | Normal-incidence reflectance, green | Normal-incidence reflectance, blue |

Decode normal components as `(byte - 128) / 127`. X and Y point along increasing U and V respectively, and Z points out of the surface.
Decode all other channels as `byte / 255`. Reflectance is already linear RGB, so skip sRGB decoding.
The path tracer computes geometric occlusion. The maps contain no baked AO or game lighting.

- `pbr/profiles.py` defines roughness, surface relief, index of refraction (IOR) or conductor F0, scattering radius in blocks, and scattering weight. These values are artistic starting points. Dielectrics use `((ior-1)/(ior+1))²` for F0. Conductors have individual RGB F0 values.
- `pbr/vanilla.py` selects a base material by resource path and applies local overlays in order. The catalog lists base roughness, metallic fraction, and IOR. For mixed textures such as ores, rails, oxidized copper, and lamps, consult the per-pixel maps.
- `pbr/maps.py` identifies regions using the vanilla palette. It estimates small surface variations from brightness within each frame, skipping differences across transparent edges and frame boundaries. These estimates cannot recover true height, microstructure, or spectra. Resource packs that change the palette need new region selection rules.
- `material.N.roughness`, `material.N.scatterRadius`, and `material.N.scatterWeight` in `transport.properties` override library values. Explicit roughness replaces per-pixel roughness for that material. Scattering radius and weight apply to the entire base material. Overlays change only local surface parameters. Use `-Dprism.sss=false` to disable subsurface scattering.

## Path tracing

Reflections use the [GGX microfacet model with Smith masking and shadowing](https://pbr-book.org/4ed/Reflection_Models/Roughness_Using_Microfacet_Theory), Schlick's Fresnel approximation, and [Heitz's visible normal sampling](https://jcgt.org/published/0007/04/01/).
The GGX slope parameter is `max(0.0025, roughness²)`. Pure metals retain only tinted specular reflection. Dielectrics also retain a diffuse component.

The triangle's UVs orient the mapped normal. Ray offsets, visibility, and projected area still use the geometric normal.
With ray cones enabled, material and base color lookups use the same mip level. Unresolved normal variation increases roughness under minification.
Real-time rendering and F2 screenshots share the reflection model. Ray Reconstruction receives diffuse color, F0, shading normal, and roughness.

### Match captured textures

Static MTL1 files contain no texture names. The loader computes SHA-256 over the width and height as little-endian uint32 values followed by the RGBA8 bytes of the top-left frame. It first zeroes fully transparent pixels.
Identical inputs with identical reflection parameters can share a binding (`native` or `alias`).
If the same input has conflicting reflection parameters (`ambiguous`), or no match exists, the renderer keeps the original shading.
The emission tool also has the source IDs, so it can distinguish blocks with identical images and different emission behavior.

## Generate the library

Install Python 3.10 or later, NumPy, and Pillow. Run this command from the repository root with new output filenames.

```sh
python3 -B prototype/native-section/bake_pbr.py /path/to/minecraft-client.jar \
  materials.pbr.zip --catalog materials.tsv
```

The exporter reads the texture inventory from the local 26.3 client, splits frames using animation metadata, and generates armor trim variants from vanilla palettes.
`non-surfaces.tsv` lists 642 other inputs, including interface assets, fonts, and color lookup tables.
The derived data is for local development. Neither the ZIP nor the source tree includes the original game images.

## Coverage and limitations

The native renderer currently traces only captured static geometry. MTL1 uses the top-left frame.
Items, entities, particles, and environment textures have channel data, but their appearance depends on the corresponding geometry and transport paths.
Water and glass surface parameters leave transparent-layer intersections unchanged. Volume transmission still uses scene optics and the existing glass connections. Normal maps do not displace geometry or change opacity.
