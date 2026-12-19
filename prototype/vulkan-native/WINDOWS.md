# PrismBounce native Vulkan renderer on Windows

The native renderer loads static scenes in Fabric 26.3. You can move the in-game camera. Geometry and emissive materials load once, while the sun, moon, and lunar phase follow the game. Restart after changing JVM options. Run this renderer separately from the voxel version on the main branch.

## Choose a JAR

Install only one native renderer JAR per game instance and leave out the voxel renderer. Both builds share the scene format, core renderer, and standard F2 screenshot entry point.

| File | Requirements and features |
| --- | --- |
| `prismbounce-native-standalone.jar` | Requires Minecraft 26.3, Fabric Loader, Java 25, and Vulkan. Use it to compare sampling and scheduling without mc-dlss, Streamline, or the Fabric Command API. It displays the native image directly and omits the six RR guide images, Ray Reconstruction (RR), asynchronous RR, frame generation, and bloom. |
| `prismbounce-native.jar` | The full build also requires Fabric Language Kotlin, a matching patched mc-dlss, Streamline, and Fabric Command API v2. It retains the RR and bloom interfaces. |

Place the selected JAR in `mods`. Both builds need an external static scene. The game continues to display the vanilla world until you set `prism.native.scene`.

## Build from source

Skip this step if you already have a JAR. Use JDK 25 and open PowerShell in `prototype\vulkan-native`.
Set `KOTLIN_HOME` to the Kotlin compiler directory containing `bin\kotlinc.bat`. Use a version that supports JVM 25, such as Kotlin 2.4.10. The standalone build bundles the Kotlin standard library.
Set `PRISM_CLASSPATH` to the semicolon-separated list of JAR paths for the 26.3 client with named mappings. Include Minecraft and its dependencies, Fabric Loader, Mixin, LWJGL (including Vulkan and shaderc), and JOML.
The full build also needs Fabric Command API v2, the patched mc-dlss, and its nested Streamline JAR.
You can pass the classpath directly with `-ClassPath $cp`.

```powershell
.\build.ps1 -Standalone
```

Omit `-Standalone` for the full build. The JAR goes in `build`.
Keep `prototype\native-emission` and `prototype\native-section` alongside `prototype\vulkan-native`. The former supplies build sources and the latter helps generate hardware ray tracing metadata. The source distribution excludes dependencies and private scenes.

## Launch

Add the following JVM arguments in your launcher, replacing the scene path.
Place `geometry.pbm`, `materials.mtl`, and `emission.pbe` next to `scene.properties`. See the [README](README.md) for an example.
The first sample uses the reuse pipeline. With `samples=1`, each pixel receives at most one primary shading sample. Auxiliary candidates can still trace additional rays.

```text
-Dprism.native.scene=D:\Prism\scene\scene.properties
-Dprism.transport=wavefront
-Dprism.restir=combined
-Dprism.rt.clustered=false
-Dprism.rt.partitioned=false
-Dprism.rt.dispatch=ser
```

| Mode | How to select it |
| --- | --- |
| Original renderer | Supply only the scene path to use the default `legacy` mode. You can keep the new JAR installed. |
| Scene ReSTIR | `-Dprism.restir=realtime` uses local emitter proposals and short paths. Omit `prism.transport` and start with `samples=1`. |
| Real-time transport | `-Dprism.transport=realtime` uses a bounded light budget, volume scattering and directional guiding. |
| Reference transport | `-Dprism.transport=reference` samples light families independently and accumulates stationary views in the standalone renderer. |
| Combined sampling | `-Dprism.transport=unified` defaults to `combined`. Set `-Dprism.restir=independent` to sample materials, lights, and the atmosphere independently. Independent mode uses the same subsurface scattering mixture and can use the same aperture with `area=true`. |
| Wavefront scheduling | `wavefront` requires `combined`. It processes initial indirect paths one bounce at a time. The final shader handles reuse and additional samples. |
| Require hardware traversal | `-Dprism.native.rays=hardware` requires compatible scene metadata and hardware. The default `auto` permits a software BVH fallback. |
| Shader Execution Reordering (SER) | Disable CLAS and PTLAS, then select `ser`. Unsupported devices fall back to compute. To force compute, set `-Dprism.rt.dispatch=compute`. |

## Sun, moon and clouds

Overworld skies default to `-Dprism.celestial=true -Dprism.moonPhase=auto`.
The renderer reads the sun and moon positions and the lunar phase from the current frame, including custom timelines.
A fixed phase affects only the rendered appearance. The moon still rises and sets.
For example, launch with `-Dprism.moonPhase=first_quarter` to preview a first-quarter moon at night.
Check `PRISM_CELESTIAL` at startup and on phase changes for the phase and angles the renderer read.

| Phase | `prism.moonPhase` | Illuminated fraction |
| --- | --- | ---: |
| Full moon | `full_moon` | 100% |
| Waning gibbous | `waning_gibbous` | 85.4% |
| Third quarter | `third_quarter` | 50% |
| Waning crescent | `waning_crescent` | 14.6% |
| New moon | `new_moon` | 0% |
| Waxing crescent | `waxing_crescent` | 14.6% |
| First quarter | `first_quarter` | 50% |
| Waxing gibbous | `waxing_gibbous` | 85.4% |

At a given elevation under clear skies, direct moonlight scales with illuminated area. Waxing and waning moons illuminate opposite sides of the disk. A new moon contributes no direct moonlight, though faint night airglow and scene emission remain.
The phase affects the visible disk, surface lighting, soft shadows, indirect light, sky scattering, and volumetric fog.
Lighting history resets when the phase changes, the center of either disk crosses the horizon, or time jumps significantly.

Clouds are independent of the lunar phase. Camera rays and rays from the ground to the moon sample the cloud map separately, so an obstruction at one point applies only to that sightline. The cloud pattern stays fixed to the capture and does not simulate live wind or rain.

`-Dprism.moonStrength=0.015` sets the full moon's lighting scale (0 to 1). `-Dprism.moonRadiusDegrees=1.25` sets its angular radius (0.1° to 10°).
Increasing the radius widens the penumbra while preserving total illumination at a given phase. The defaults are artistic choices without calibration to measured illuminance.

`-Dprism.celestial=false` restores the fixed sun. Dimensions without an Overworld sky also keep a fixed light source.
In `scene.properties`, `skyScale` scales sunlight, moonlight, and skylight together. Set it to 0 to leave only scene emitters.

## Feature flags

This table uses the combined sampling preset. Set booleans with `-Dprism.NAME=true` or `-Dprism.NAME=false`. Names are case-sensitive. See [Transport settings](TRANSPORT.md) for full details and defaults.

| Checklist | Feature | Options and requirements |
| --- | --- | --- |
| 01–02 | Robust ray origin offset and hashed alpha | All paths share the offset. `hashedAlpha` and `coverageMips` default to on. |
| 03–05 | Emissive textures, triangle solid angles, and product warping | PBE1 data supplies the texture distribution. `solidAngle` and `warpProduct` default to on. |
| 06–07 | Separate sky, sun, and moon sampling and portals | `skySampling` defaults to on. Portals come from `transport.properties`. |
| 08 | ReGIR | Set `regir` to `grid`, `onion`, or `off`. |
| 09 | CLTC and EON BRDF | `cltc` and `eon` default to on. The scene controls roughness. |
| 10–16 | Material-specific shaders, reduced SER live state, half precision, active path compaction, subgroup queues, ray sorting, and bounded workgroups | In `wavefront` mode, use `materialShaders`, `halfState`, `subgroupQueue`, `raySort`, `persistentThreads`, `waveGroups=1024`, and `waveMiB=64`. Select SER separately. |
| 17–18 | PT compression and temporal gradients | Each PT record takes 16 bytes. `temporalGradient` defaults to on. |
| 19–21 | Area ReSTIR, Conditional ReSTIR, and two-level Monte Carlo | `area` and `twoLevel` default to off. `conditional` defaults to on. `twoLevel` adds a six-direction incident light cache of 4 MiB per renderer. |
| 22–24 | Persistent world-space reservoirs, neural sparse sampling, and ReSTIR-MCMC | `worldReservoirs` defaults to on. `adaptive=true` enables `neural`, which you can disable separately. `mcmc` defaults to off. |
| 25–26 | ReSTIR SSS and collaborative filtering | `sss` requires a positive scattering radius, a weight from 0 to 1, and triangles of the same material connected by shared edges. `collaborative` requires subgroup shuffle and ballot. Disabling it retains bilinear filtering. Set `bilinear=false` for nearest-neighbor sampling. |
| ReSTIR DI / GI / PT Enhanced | Direct and indirect lighting, joint replay, mutual neighbor pairing, and duplicate counts | `di`, `gi`, `pt`, `jointPT`, and `spatial` default to on. `spatial` can pair current-frame candidates starting on the first frame. `jointPT` requires DI and PT. `disocclusion` selects extra current-frame neighbors when history is invalid. `colorTarget` uses the root mean square of RGB to select candidates. |
| ReSTIR PG and NEE-AT | Path guiding and global and local light feedback | `guiding` and `neeAT` default to on. |
| Volumetric ReSTIR and Hillaire | Reuse of local, sky, sun, and moon lighting in ground fog and atmospheric lookup tables | `volumeReuse` and `atmosphere` default to on. |
| ReSTIR SMS / MNEE | Smooth planar reflection, refraction through up to two panes, and interface sequence reuse for local lights, the sun, the moon, and the sky | `sms` and `extendedGlass` default to on. Supply optical materials or `fog-optics.bin`. The sun, moon, and sky also work without local lights. Disabling `sms` preserves DI emitter point reuse. |
| SHaRC | Train, resolve, and query a world-space radiance cache | `-Dprism.sharc=true -Dprism.sharc.sdk=D:\SDK\SHARC` requires the [pinned SDK](TRANSPORT.md#spatially-hashed-radiance-cache) and compatible device features. |
| Hero wavelength / RGB2Spec | Four-wavelength materials and lighting | Set `spectral=true`. Supply `srgb.coeff` or use the built-in fit. |
| Adaptive sub-1 SPP and V-buffer | Adaptive shading updates with full-resolution visibility and guides | Set `adaptive=true`. `maxReuseFrames=8` limits consecutive skipped updates per pixel. Set it to 0 to refresh every pixel. The V-buffer is always active in `combined` mode. |
| GPU light tree and ray cones | GPU tree construction and material texture footprints | `gpuLightTree` and `rayCone` default to on. |
| BLAS compaction and opacity micromaps | Standard KHR triangle acceleration structures | `rt.compact=true` and `rt.opacity=true` each disable CLAS and PTLAS. |

## Scene settings

Save this example as `transport.properties` next to `scene.properties`. Adjust coordinates and material IDs for your scene.
Each portal uses one corner and two edge vectors in capture space. Portals only guide sampling.
Material IDs such as the 7 in `material.7` are zero-based. Distances are in blocks.

```properties
roughness=0.6
material.7.roughness=0.85
material.7.scatterRadius=0.06
material.7.scatterWeight=0.5
apertureRadius=0.02
focusDistance=8
portals=1
portal.0=4 1 5, 2 0 0, 0 3 0
```

Generating hardware metadata and micromaps from the original section captures requires Python 3.10 or later and NumPy.
Start with a destination directory containing the scene files above and no previous ray metadata.
The tool checks triangle order and material fingerprints and refuses to overwrite existing metadata.

```powershell
python .\prepare_ray_layout.py D:\Prism\captures D:\Prism\scene --opacity-level 5
```

Opacity micromaps (OMMs) use base-level opacity. The shader resolves partially transparent microtriangles.
`-Dprism.rt.compactMiB=64` caps the storage for compaction destinations per batch.
`-Dprism.historyMiB=272` sets a combined budget per renderer for the two history buffers and current-frame paired candidates. It excludes the visibility buffer, light feedback, wavefront queues, and other GPU resources.

## VCM for standard F2 screenshots

`unified` and `wavefront` enable `f2Vcm` by default. Pressing the screenshot key (F2 by default, rebindable) locks the camera, sun and moon positions, lunar phase, and cloud settings. By default, the renderer accumulates one iteration per rendered frame.
Screenshots use the game's usual directory, filenames, and notifications.

| Setting | Effect |
| --- | --- |
| `f2Samples=16` | Number of iterations |
| `f2LightLog2=17` | Base-2 logarithm of the number of light paths per iteration |
| `f2Radius=0.125` | Initial merging radius |
| `f2MergeLimit=32` | Sample limit per neighboring hash bucket, from 1 to 1,024 |

Light paths can start on emissive blocks, the sun, the illuminated part of the moon, or the sky.
For the sun, moon, and sky, the first connection vertex must be within 64 blocks of the camera. Camera paths estimate contributions beyond that range.

For high-resolution screenshots, set `-Dprism.f2Rows=256` to process only 256 rows per frame. Each iteration builds the photon map once.
For example, a 2,160-row image takes 144 rendered frames at 16 iterations. The default of 0 processes the entire image at once.

The screenshot includes only the native scene, excluding the HUD, DLSS, and display post-processing. Leaving the scene or changing the render target cancels an unfinished capture.
Regular frames, panoramas, and screenshots requested by other callers skip VCM. Set `-Dprism.f2Vcm=false` to restore standard screenshots.

## Startup logs

- `PRISM_TRANSPORT`, `PRISM_PASSES`, `PRISM_WAVEFRONT`, and `PRISM_RESTIR` report active variants, sampling, and storage.
- `PRISM_NATIVE_RAYS` identifies the ray traversal backend in use.
- `PRISM_RT_OPACITY_MICROMAP`, `PRISM_OMM_DISABLED`, and `PRISM_BLAS_COMPACT` report micromap activation, fallback, and compaction progress, respectively.
- `PRISM_SHARC_INIT` or `PRISM_SHARC_DISABLED` reports the external cache status.
