# Native transport on Windows

Build the native JAR using the 26.3 classpath in [README](README.md). Keep the scene switch
`-Dprism.native.scene=C:\capture\scene.properties` in every run. Modes are read at startup.
Use the same scene and exposure when comparing results. `PRISM_TRANSPORT` lists the selected
shader features. Check `PRISM_NATIVE_RAYS` for the actual traversal and dispatch.

## Surface and environment

| Launch options added to the scene switch | Path |
| --- | --- |
| `-Dprism.transport=legacy` | Standalone DI, scene, fog or independent mode. Includes the common hit reconstruction and origin offset changes. |
| `-Dprism.transport=unified -Dprism.restir=independent` | Independent paths with the new material, light and atmosphere sampling. |
| `-Dprism.transport=unified -Dprism.restir=di` | Same lighting with direct sample reuse. |
| `-Dprism.transport=unified -Dprism.spectral=true` | Four wavelengths per path, RGB2Spec surface response. |
| `-Dprism.transport=unified -Dprism.rt.compact=true -Dprism.rt.opacity=true -Dprism.rt.dispatch=compute` | Standard KHR geometry with compacted BLAS and PBO2 cutouts. |

The unified preset enables the following boolean properties. Override a property with
`-Dprism.NAME=false` to isolate it.

| NAME | Scope |
| --- | --- |
| `hashedAlpha` | Stable per-sprite subtexel thresholds for fractional coverage. Fully opaque and transparent texels stay exact. |
| `rayCone` | Propagated ray footprint and linear-light MTL1 mipmaps. Color filtering does not change the intersection policy. |
| `solidAngle`, `warpProduct` | Solid-angle triangles with an optional receiver cosine warp. Small or nearly singular projections use the area branch. Both share a mixture with the emission texture distribution. |
| `eon`, `cltc` | Rough diffuse energy compensation and clipped cosine sampling with a uniform defensive lobe. Setting `cltc=false` uses cosine sampling of EON. |
| `skySampling` | Equal-solid-angle sky CDF, separate solar disk, optional aperture proposals. Direct lighting and BSDF hits use complementary weights. |
| `atmosphere` | Static spherical transmittance, multiple scattering and sky-view tables, plus finite-segment aerial perspective. The solar direction is the captured renderer's fixed direction. |

Optional `transport.properties` lives next to `scene.properties`. Portal coordinates are
capture-relative blocks. Each row contains one corner and two independent edge vectors.
The portal is a sampling hint and creates no geometry. Omit the entries when there is no
known aperture. The maximum is 64. Material numbers are zero-based MTL1 IDs.

```properties
seaLevel=63
roughness=0.6
material.7.roughness=0.85
portals=1
portal.0=4 1 5, 2 0 0, 0 3 0
```

Spectral transport is opt-in. Supply an sRGB RGB2Spec model as `srgb.coeff` (little-endian
SPEC format) or let the loader fit a small 12³ table per dominant channel. The observer
uses analytic CIE fits with a white-balanced daylight approximation. Emission inputs,
the atmosphere and local direct estimates are RGB. There is no measured spectral material
library. The shader multiplies sampled reflectance along the path before integration.

## Static geometry

Both `prism.rt.compact` and `prism.rt.opacity` select conventional KHR triangle BLAS/TLAS
in place of the default CLAS/PTLAS request. Compaction waits for the renderer's build
fence, copies only smaller BLAS, rebuilds TLAS and retires the old allocations on the
copy frame's fence. Look for `PRISM_BLAS_COMPACT` after several frames. It uses
synchronous RR. Peak allocation includes source and destination BLAS during the copy.

For OMM run `python prepare_ray_layout.py CAPTURE_DIR CLEAN_SCENE_DIR --opacity-level 5`
using the original section packets and a scene copy without ray metadata. This generates
`native-opacity.bin` together with its hash in `ray-layout.properties`. PBO2 keeps
fractional texels unknown. Optics sidecars can override an opaque material, so all
glass indices are forced to unknown during upload. Missing OMM data or device support
leaves ordinary shader coverage active. Check `PRISM_RT_OPACITY_MICROMAP` and
`PRISM_OMM_DISABLED`.

## Implementation references

- [Vulkan acceleration structures](https://docs.vulkan.org/spec/latest/chapters/accelstructures.html) and [four-state opacity micromaps](https://docs.vulkan.org/features/latest/features/proposals/VK_KHR_opacity_micromap.html)
- [Triangle solid angle](https://pbr-book.org/4ed/Shapes/Triangle_Meshes) and [product warps](https://doi.org/10.1111/cgf.14060)
- [EON and CLTC](https://jcgt.org/published/0014/01/06/), including the published fit coefficients
- [Hillaire atmosphere](https://doi.org/10.1111/cgf.14050), [RGB2Spec](https://github.com/mitsuba-renderer/rgb2spec) and [analytic observer](https://jcgt.org/published/0002/02/01/)
