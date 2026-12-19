# Distant terrain geometry from Minecraft 26.3 density fields

`prism_proxy` generates the terrain boundary for the default Overworld directly from a world seed.
Supply a square horizontal region and its nearest depth in camera space. CUDA produces axis-aligned rectangles. A standalone command-line tool exports them as a binary PLY file for Blender, MeshLab, and similar tools.

This prototype targets unmodified natural terrain. Fabric and Vulkan scene integration are still pending.

## Build

You need an NVIDIA toolchain with CUDA C++20 support, CMake 3.24 or later, Python 3, NumPy, and the upstream 26.3 world generation configuration.
The build compiles the [upstream noise implementation](https://github.com/bonquifo/minecraft-terrain-cuda/tree/bde7134d2883b4ff482c9a6019ca74408c26dea0) as an external source dependency under its [MIT license](https://github.com/bonquifo/minecraft-terrain-cuda/blob/bde7134d2883b4ff482c9a6019ca74408c26dea0/LICENSE). It generates the density evaluator from locally exported data.

First, check out the pinned upstream revision. The initial export requires JDK 25.
`export-ir` exports only the generation graph and material rules.

```sh
git clone https://github.com/bonquifo/minecraft-terrain-cuda.git
cd minecraft-terrain-cuda
git checkout bde7134d2883b4ff482c9a6019ca74408c26dea0
cd oracle
sh gradlew oracle -Pcmd=export-ir
```

On Windows, run `powershell -File oracle/regen.ps1 -Command export-ir` from the upstream root to export the configuration.
If you already have `overworld_ir.json` and `overworld_terrain.json`, use their directory directly.

Return to the PrismBounce root and build in a CUDA environment. Replace 120 with the architecture number for your target NVIDIA GPU.

```sh
cmake -S prototype/far-terrain-cuda -B build/far-terrain -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_CUDA_ARCHITECTURES=120 \
  -DMCCUDA_SOURCE=/absolute/path/to/minecraft-terrain-cuda
cmake --build build/far-terrain
```

To specify the export directory, pass `-DMCCUDA_WORLDGEN=/absolute/path/to/config`.
Keep the selected `overworld_ir.json` in place. The executable reads it at runtime. Rebuild whenever the generation graph changes.

## Generate a proxy

```text
prism_proxy SEED ORIGIN_X ORIGIN_Z SPAN_BLOCKS NEAREST_DEPTH OUTPUT_WIDTH OUTPUT_HEIGHT VERTICAL_FOV FILE.ply
```

This example generates a 1,024×1,024-block region for seed 123456789. At a nearest depth of 100,000 blocks, 4K output, and a 70° vertical field of view, the horizontal sampling pitch is 16 blocks.

```sh
build/far-terrain/prism_proxy 123456789 0 100352 1024 100000 3840 2160 70 far.ply
```

- `NEAREST_DEPTH` is the minimum view-space depth of the entire region along the camera's forward axis, in blocks. The caller supplies it. Pass 0 to sample every block column when exporting a small region in detail.
- `OUTPUT_WIDTH` and `OUTPUT_HEIGHT` are the final output dimensions in pixels.
- In the PLY, X and Z are relative to the requested origin. Y is the vanilla world height. The `world_origin` header entry gives the translation back to world coordinates.

## Algorithm and error bounds

1. **Choose the pitch.** The grid uses a world-aligned power-of-two pitch. Let `f` be the focal length in pixels and `a` and `b` the tangents of the horizontal and vertical half-angles of view. For a horizontal square of side `s` inside the frustum at forward depth at least `z`, the projected diameter is bounded by `s × f × sqrt(2 × (1+a²+b²)) / z`. Increase the pitch only when the bound stays at or below one pixel and the region origin and span both align with the grid. A pitch of 1 uses the vanilla integer block columns. Coarser cells use the integer column at the center.
2. **Classify density.** Reuse the upstream seed tables and vanilla volume evaluation order. At pitches of 8 blocks or more, coarse cell centers align with the vanilla four-block interpolation grid, so only those columns need lattice samples. Divide the full height into eight-block segments. In each channel, vanilla Y interpolation by repeated addition is monotonic within a segment, so all eight discrete values lie between the first and last. At build time, the actual density graph generates an interval evaluator that propagates conservative bounds to the final density. If the interval has one sign throughout, write an all-empty or all-solid mask. If it crosses zero or the result is uncertain, call the upstream evaluator for all eight positions.
3. **Extract exposed faces.** Occupancy transitions within a column yield top and bottom faces. Side faces span heights where the current column is solid and its neighbor is empty. Merge contiguous side faces across eight-block segment boundaries. Each batch samples one extra ring of neighbors and emits only the faces it owns. Adjacent requests with the same pitch and alignment follow identical sampling rules. The renderer must supply transition geometry between different pitches.
4. **Compact and export.** A GPU prefix sum compacts the face records. Each 16-byte record holds the horizontal position, lower and upper heights, and orientation. The batch pitch supplies the horizontal size. Only the command-line export downloads the records to the CPU and expands them into PLY geometry.

Output statistics report sampled columns including the border, segments classified as a whole, segments evaluated point by point, and emitted faces.
`scalar_density_queries` counts only point evaluations of the final density. Lattice noise evaluation has a separate cost.

The reference geometry consists of unit cubes where `final_density > 0`. At pitch 1, the goal is to preserve every exposed face of those cubes.
The model excludes aquifers, surface materials, biome extensions, subsequent carving, structures, vegetation, and edits in saved worlds.
Coarser pitches retain layers, cave ceilings, and overhangs at sampled columns. The projected footprint bound cannot constrain unsampled heights, small emitters, or cave opening coverage. A subpixel pitch criterion therefore gives no image-wide pixel error guarantee.

## Standalone projection experiment on Mac

On an Apple M3, the ARM CPU computes sparse vanilla noise lattice values from the seed in double precision.
The OpenCL GPU interpolates and classifies them, producing a 48-byte occupancy mask per column. Each bit represents one world height, allowing caves and overhangs in the same column.
Vanilla Java generates a separate full-resolution reference used only for comparison. The experiment also exports a PLY for inspection.

### Setup and results

The experiment used seed 123456789 in the default 26.3 Overworld. Two 1,024×1,024-block regions started at (0, 100352) and (−1024, −1024). The heights of the topmost solid surfaces in vanilla ranged from −29 to 105 and −53 to 209, respectively.

The level camera at Y=96 faced the region center at 3840×2160 with a 70° vertical field of view.
At each distance, each region was viewed from eight headings, covering 0°, 37°, 90°, 143°, and their opposites.
Distance is the nearest forward depth of the terrain bounding box. Each metric below is the maximum over the 16 views at that distance.

| Nearest depth (blocks) | Pitch (blocks) | Skyline height difference in the same screen column (px) | Symmetric 2D silhouette distance (px) | Surface height difference at matching XZ, including occluded points (px) | Largest per-pixel coverage change (percentage points) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 8,000 | 2 | 3.663 | 0.720 | 20.422 | 33.1 |
| 16,000 | 4 | 1.832 | 0.750 | 9.590 | 24.0 |
| 32,000 | 8 | 0.916 | 0.656 | 5.769 | 15.5 |
| 64,000 | 16 | 0.550 | 0.497 | 3.177 | 22.2 |
| 100,000 | 16 | 0.353 | 0.322 | 2.034 | 12.5 |
| 200,000 | 32 | 0.300 | 0.252 | 1.010 | 8.1 |

### How to read the measurements

For each horizontal sample, the projection program traverses the XZ grid, projects each continuous solid height interval onto the screen, and merges the intervals to determine coverage.

- **Skyline.** Each screen pixel uses 512 rays at different horizontal positions. Vertical coordinates use floating-point perspective projection.
- **2D silhouette.** The program extracts solid–sky boundaries at 64×64 subsamples per pixel and computes the symmetric Hausdorff distance between the two boundary point sets. The region is an isolated crop with empty space outside, so its cut faces also contribute to the boundary.
- **Coverage.** The fraction of solid samples in each original screen pixel gives its coverage. Several extreme views were measured again at 128×128 subsamples.
- **Surface height.** At the center of each vanilla horizontal cell, compare the topmost solid surface in vanilla and in the proxy. With a level camera and identical XZ coordinates, the vertical difference in pixels equals focal length times absolute height difference divided by the point's actual forward depth.

At 100,000 blocks, the largest surface difference occurred at X=−82, Z=−680. The vanilla surface was at Y=−53 and the proxy at Y=79, a projected difference of 2.034 px. Rays to the centers of both top faces showed that foreground terrain occluded both points in that view. Across all views at this distance, the largest 99th percentile of per-column differences was 0.336 px.

At pitch 1, occupancy masks matched vanilla bit for bit across all 8,192 reference chunks in both regions. Every column actually sampled at coarser pitches also matched bit for bit.
A separate near-field render used a 128×128-block crop at a nearest depth of 1,000 blocks. A camera-facing block at that depth was about 1.54 px wide. All three geometric error metrics were zero.

At 8,000 and 16,000 blocks, the skyline difference reached at least one pixel in 10/16 and 8/16 views, respectively.
Restricting the comparison to the central 80% of the projected width still yielded 9/16 and 6/16 views, respectively.
A steep contour can move horizontally by less than a pixel and still cross several blocks of height in a single screen column.
These results cover the sampled views and natural density geometry. They exclude game materials, fluids, vegetation, structures, and temporal stability.

### Reproduce the experiment

Use macOS with an OpenCL GPU, Xcode Command Line Tools, JDK 25 or later, a Kotlin compiler targeting JVM 25 (set `KOTLIN_HOME` to the compiler directory), Python with NumPy 2, SciPy, and Pillow, the pinned upstream source above, and the vanilla 26.3 server distribution JAR.
Set `JAVA_HOME` and `PYTHON` to select the runtimes if needed.

```sh
bash prototype/far-terrain-cuda/mac/run.sh /path/to/minecraft-terrain-cuda \
    /path/to/minecraft-server-26.3.jar build/far-terrain-mac
```

The output directory contains the following files.

- `projection.png` overlays geometric coverage from the same camera view.
- `measurements.json` records per-view measurements, camera settings, and repeat measurements.
- `mountain-100000.ply` contains the second region's proxy at 100,000 blocks. The isolated mesh includes cut faces. Its header records the world origin and horizontal pitch.
- `work/` retains the original reference and GPU masks for each pitch.

## Direct pixel output on M3

In the Mac prototype, `--pixels` passes the sparse density lattice directly to OpenCL. Each workgroup handles one screen pixel.
Subrays traverse cells from near to far. Each cell is one pitch wide and eight blocks high.
A subray evaluates the eight occupancy bits only on entering a cell and stops at its first hit. Those bits exist only for that local calculation.
The GPU combines coverage, premultiplied linear color, and nearest hit depth into output ready for the current view.
Shading currently uses height and face normals. Vanilla materials, lighting, and multi-tile compositing remain future work.

From the repository root, use the `mac_proxy` version with pixel output and the preceding experiment's build directory.

```sh
work=build/far-terrain-mac/work
"$work/mac_proxy" "$work/data/gamedata/26.3/overworld_ir.json" \
    prototype/far-terrain-cuda/mac/proxy.cl 123456789 -1024 -1024 1024 16 \
    mountain.rgba-depth --pixels 100000 90 64
```

The last three arguments specify nearest forward depth in blocks, heading in degrees (0 toward +Z and 90 toward +X), and samples per pixel axis (1 to 64).
The camera uses 4K resolution, a 70° vertical field of view, and a level view from Y=96 toward the crop center.

### Output format

The header contains four little-endian int32 values for the projected bounding box's left edge, bottom edge, width, and height. The screen center is the origin.
Rows run from bottom to top. Each pixel stores premultiplied linear RGBA8 followed by a float32 nearest forward depth in blocks. Misses use positive infinity.
Depth is the minimum over covered subsamples. A single depth cannot preserve multiple occlusion layers within a pixel.

The optional `depth` mode of `project` appends the nearest depth for each original screen pixel to the reference output as little-endian float64 values in X-then-Y order.

### Results at 100,000 blocks

The projected box measured 16×7 pixels. Of its 112 pixels, 67 had hits spanning a 16×5 region. The payload took 896 bytes plus a 16-byte header.
At 64×64 subsamples, an independent CPU projection at the same pitch matched the M3's quantized coverage and nearest depth for every pixel.
Compared with vanilla terrain sampled at every block, the maximum coverage difference was 11.43 percentage points. The largest nearest-depth difference among the 67 hit pixels was 36 blocks.

The CPU still prepares the five-channel density lattice upstream, with 4,096 columns and 49 levels per column totaling 4,014,080 bytes. The experiment verified direct pixel evaluation. Real-time throughput remains unmeasured.
