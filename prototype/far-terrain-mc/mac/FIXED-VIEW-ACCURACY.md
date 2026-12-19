# Fixed-view terrain at 3,200 chunks

This experiment uses the recorded snow view from Minecraft Java 26.3 with 16 live chunks, a 960 × 540 framebuffer and a 60° vertical field of view. The archive stores a single camera pose. Its projection and sampling pattern form part of the quality result.

## Generating outer geometry

The camera-facing grid follows radial lines. A cell with high projected relief is subdivided in both directions. Edge vertices interpolate on the coarser neighbor's line to avoid cracks. Below sea level a seed query reads the top block's fluid state. Narrow caves, individual trees and structures can elude a corner-based relief estimate.

The dense reference accepts a list of native tiles, each 256 × 256 blocks. Cells crossing the boundary are clipped against occupied chunk footprints before serialization, preserving geometry and texture coordinates on the remaining pieces. Inside a native tile the original section meshes retain block models, atlas UVs, tint, lighting, cutout alpha and liquids. Outside these tiles and the inner native band the dense reference uses a sampled height field with biome-based material and canopy estimates.

The test bundle supplies a recorded survey, the seed-query results, the native tile list, the compact mesh ranges and the original inner archive. With Python and NumPy, run the following commands at the bundle root. Use a new output directory for the dense pages.

```text
python generator/plan_surface_queries.py data/survey-refined.npz data/camera.json prepared
python generator/build_adaptive_reference.py data scenes/r320.pxv dense
python generator/assemble_verified_scene.py scenes/r320.pxv replay.pxv parts/ring.pxm parts/patches.pxm parts/new-native.pxm parts/residual-native.pxm parts/field.pxm
```

The planner writes sorted block-column queries, lookup keys and cell subdivisions. To repeat the seed queries, compile DetailSurvey.java alongside GenerateOracle.java with the 26.3 client classpath. Run DetailSurvey with the coordinate file, output file, client assets JAR and optional seed. The supplied data directory already has the resulting detail.bin.

## Checking the result

At the fixed pose, collect the opaque and cutout hits from the original meshes, then peel the transparent layers and retain the original vertex attributes and draw order. A normal terrain pass compares the candidate with the full reference in the same frame. Compare at pixel centers and on a 4 × 4 offset grid, before and after drawing translucent terrain. In the presence of a discrepancy, restore the overlapping source draw ranges and repeat the comparison. The standalone verifier records the bitwise differences and hashes of all 136 input buffers in each run.

```text
python generator/verify_raster_samples.py captures final3200Verify0 sample-hashes.json
```

To audit the terrain model separately, reserve full native chunks before selecting corrective tiles. Independent vanilla surfaces closer to the camera than the proxy give concrete counterexamples. A proxy surface in front of a sampled patch needs the surrounding native geometry to determine true visibility. Record pre-correction results before promoting a patch. The choose_native_tiles.py utility adds tiles identified by a development set of column-height residuals. Keep the final validation set separate. Save-identity differences, including individual trees, can be resolved by reading the actual block palettes in both snapshots.

Zero differences in the normal terrain passes verify raster equivalence to the chosen reference at the measured sample positions. A complete native-world comparison requires original terrain in every region that can affect those positions. Moving the camera, changing the framebuffer, animating textures or lighting, and using secondary path-tracing rays all change the sampling problem.
