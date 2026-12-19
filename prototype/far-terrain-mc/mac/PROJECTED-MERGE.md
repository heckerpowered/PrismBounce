# Fixed-camera outer terrain face merging

The input is a PXV1 triangle archive from the native sample-feedback bake. This experiment uses the snow camera at 960 × 540 and the 96–192 chunk band of the 192-chunk archive. The cutoff uses horizontal distance to the section center. The perspective projection, section ownership and atlas come from the captured Minecraft terrain pass.

## Generate and screen candidates

Run these scripts alongside `projected_faces.py`, `transparent_coverage.py` and `translucent_peel.py` with NumPy installed.

```sh
python merge_projected.py propose base.pxv plan.json --minimum 1536
python merge_projected.py bake base.pxv plan.json candidate.pxv
python merge_projected.py bake base.pxv plan.json ids-original.pxv --tag original
python merge_projected.py bake base.pxv plan.json ids-proxy.pxv --tag proxy
```

The search groups primitives in one draw range with a common axis-aligned plane, facing direction and atlas UV bounds. It considers nearby face centers, picks a triangle or quad by estimating raster coverage at the center and 4 × 4 jitter positions, and keeps the original sprite rectangle. Water remains a sortable quad. A merge can bridge a gap. The projection envelope limits the size of that change independent of sample phase. Material sampling, interpolation, alpha testing and translucent blending are checked in a separate replay.

For each nonempty group the archived source and its replacement project into one screen rectangle. Positive clip W makes each projected triangle convex. The diagonal therefore bounds the bidirectional Hausdorff distance between the two projected surface sets. Bounds are rounded out to 1/64 pixel and expanded by another 1/64 pixel per edge before testing their squared diagonal against one. This is an incremental surface bound at the recorded camera relative to the input PXV1. It does not certify continuous visibility, shading or native geometry omitted before this merge.

## Replay and verify

Use the isolated Mac terrain replay with the three original PXM1 pages in their original order, the candidate PXM mesh, a shared foreground below 1,536 blocks, and all 17 sample phases. Capture RGBA8 and D32F after the opaque/cutout draw and again after translucency. For the ID pass, use the two diagnostic PXM meshes as inputs, enable face IDs and use the existing translucent peel feedback pack. RGB bit 23 marks an archived surface and the low 23 bits encode its merge group. Geometry and atlas alpha testing are preserved for attribution.

```sh
python assign_merge_failures.py plan.json native-comparison-prefix owners-prefix rejected.json
python merge_projected.py bake base.pxv plan.json selected.pxv --exclude rejected.json
```

Replay the selected mesh against the native pages using the original terrain shaders. If samples still differ, roll back groups whose bounds overlap those residual samples and render the new mesh again.

```sh
python merge_projected.py bake base.pxv plan.json strict.pxv --exclude rejected.json --reject selected-comparison-prefix
python certify_merge.py base.pxv plan.json strict.pxv geometry.json
python projected_faces.py certify strict-comparison-prefix
```

The geometry checker reads the exported meshes, matches the ordered primitive records to the edit list, checks every affected vertex against its box with rational arithmetic and checks all unedited ranges byte for byte. Run it with normal Python assertion checking enabled. The pixel comparison requires separate captures with the final, untagged mesh. The optional `--colour-only` switch on attribution and residual filtering produces an image-only comparison that permits D32F changes. A new resolution, camera or sample pattern requires a new evaluation.

## Select merges by rendered appearance

Pass `--image-driven` to `propose` to try one replacement per coplanar, same-facing atlas group within a draw range, including groups that extend across multiple pixels. Starting from a previously color-exact PXV1 preserves its accepted edits. Use `--colour-only` for attribution and residual rollback, then compare all four output channels of both terrain passes with the original terrain shaders against the native pages. Depth differences are recorded separately.

The geometric checker validates the generated triangles and their projected boxes in either mode. For image-driven plans it also reports the longest actual replacement triangle edge and counts groups with an edge longer than a pixel. Appearance acceptance comes from the paired GPU framebuffer reads at the tested camera and sample locations.

## No-fog terrain replay and catalogue bounds

For Minecraft 26.3, install the optional `prism-far-test-fog.jar` in the test instance and start it with `-Dprism.far.testNoFog=true`. This selects the vanilla clear-fog uniform at client initialization. Remove the JVM option on the next launch to restore the default. Both sides of the far terrain replay bind the same fog uniform. Camera metadata still records the level's environmental parameters.

`material_merge_catalogue.py` extends an existing, disjoint plan with unused coplanar faces that share native UV bounds, orientation and similar light and tint. Its arguments are the source PXV, the previous plan, its excluded IDs and a new catalogue path. Each group has two choices, the original primitives or the one proposed replacement. Triangle savings are additive across these disjoint groups.

`merge_constraints.py` accepts paired native OPAQUE and TRANSLUCENT RGBA8 readbacks for the pixel center and the 4 × 4 sample grid. Each observed wrong sample requires at least one local choice to change. The local set conservatively includes both the old and new triangles, allowing for a component-wise raster setup error of up to 1/16 pixel. This model assumes a fixed camera, pixel-local terrain shading and unchanged relative ordering of surviving geometry. Integer optimization selects the next combination to render. A feasible LP dual bounds the minimum cost to undo conflicting merges. Every feasible upper bound requires an independent replay of the actual combined archive.

```sh
python merge_constraints.py base.pxv catalogue.json probe.pxv --observation scene.json path/to/capture-prefix
python verify_choices.py . base.pxv
python certify_merge.py base.pxv catalogue.json scene.pxv geometry-check.json
```

For additional probes, repeat `--observation` with the decision file and paired reads from each earlier probe. Supply only captures sharing the source, material state, camera and sample pattern. The evidence bundle includes the sampled counterexample colors and the dual certificate. Pass `--captures DIR` to `verify_choices.py` to recheck these colors against locally retained raw GPU readbacks. The bound concerns the given catalogue at the calibrated samples. Check additional phases, depth and camera motion separately.
