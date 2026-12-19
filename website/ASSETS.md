# PrismBounce website assets

Open `index.html` directly or serve this directory as the root of a static site. The page requires no build step, remote fonts, or third-party scripts.

## In-game captures

The images come from static scenes captured on Windows under `build/qa-branches-1212-r1/`. See `notes.md` in that directory for the capture settings. The comparison images use lossless WebP. The full-size estate image and its preview use lossy WebP. Filenames describe the captures and may differ from the current branch's defaults.

| Website file in `images/` | Source capture |
| --- | --- |
| window.webp | Scene-ReSTIR-Window-540p-RR.png |
| window-lit.webp | Scene-ReSTIR-Whole-540p-RR.png |
| estate-raw.webp | path-transport-estate-raw.png |
| estate-rr.webp | path-transport-estate-RR.png |
| glass.webp | path-transport-glass-RR.png |
| glass-scattering.webp | path-transport-scatter-RR.png |
| estate-4k.webp | Scene-ReSTIR-4K-RR.png |
| estate.webp | Scene-ReSTIR-4K-RR.png.preview.png |

`images/terrain.webp` is an offline preview of a standalone terrain mesh from `build/far-terrain-mac/mountain-100000-close.png`.

## Hero artwork

The built-in imagegen tool generated the concept art for `images/prism.webp`, which was then converted to WebP. The original prompt follows.

```text
Use case: stylized-concept
Asset type: wide hero artwork for PrismBounce, a voxel path tracer. Image only. 
An exquisite photorealistic studio product photograph of a tiny sculptural landscape made solely out of transparent optical crystal cubes, lit by a bright white light from the upper left, on a perfectly seamless pure #FFFFFF white floor and white background. Centered stepped island of about 25 pristine crystal voxels of equal size arranged like little block mountain peaks and cascading stairs tapering to both sides, unmistakably cubic. One tallest stack slightly left of center, smaller stack on the right. Two or three loose cubes extend out along the floor. A few air gaps, precise straight edges with extremely fine bevels. View from slightly above in 3/4 isometric perspective. The whole silhouette is wide, about 2.5 times wider than tall. Ultra-wide landscape composition 2.6:1. Keep the highest point close to the top with a small white margin. Let the sculpture fill 72 percent of the width. 
Art-directed spectral dispersion: brilliant concentrated indigo, electric blue and glacial cyan light caught in the crystal facets, subtle lilac highlights and a few beautiful flashes of warm apricot, a stunning long delicate rainbow prism caustic projected diagonally across the floor toward the lower right, cool blue refracted light streaking to the left. Luminous, precise, clean, rich optical depth, gorgeous internal reflections, believable contact shadows and sharp focused caustics on the white surface. Outer image margins fade completely to pure white. Premium minimalist art direction. No lettering, no logo, no UI, no opaque blocks, no scenery, no plants, no horizon, no decoration.
```
