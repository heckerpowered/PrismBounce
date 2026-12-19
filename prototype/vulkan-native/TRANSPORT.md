# Native transport on Windows

Build the native JAR using the 26.3 classpath in [README](README.md). Keep the scene switch
`-Dprism.native.scene=C:\capture\scene.properties` in every run. Modes are read at startup.
Use the same scene and exposure when comparing results. `PRISM_TRANSPORT` lists the selected
shader features. Check `PRISM_NATIVE_RAYS` for the actual traversal and dispatch.

## Surface and environment

| Launch options added to the scene switch | Path |
| --- | --- |
| `-Dprism.transport=legacy` | Standalone DI, scene, fog or independent mode. Includes the common hit reconstruction and origin offset changes. |
| `-Dprism.restir=realtime` (legacy only) | [Scene ReSTIR](README.md#scene-restir-real-time-sampling) with short paths and local emitter proposals. Leave `prism.transport` unset. |
| `-Dprism.transport=realtime` | Budgeted light sampling, directional feedback, height fog and cloud walks, planar path MIS and optional RR specular motion. |
| `-Dprism.transport=reference` | Independent surface and volume paths, no feedback, explicit planar connections, SHaRC or F2 VCM. |
| `-Dprism.transport=unified -Dprism.restir=independent` | Independent paths with the new material, light and atmosphere sampling. Uses the same scattering mixture and, with `-Dprism.area=true`, the same lens as combined mode. |
| `-Dprism.transport=unified -Dprism.restir=di` | Same lighting with direct sample reuse. |
| `-Dprism.transport=unified -Dprism.spectral=true` | Four wavelengths until dispersion selects one, RGB2Spec surface response and optical absorption. |
| `-Dprism.transport=unified -Dprism.rt.compact=true -Dprism.rt.opacity=true -Dprism.rt.dispatch=compute` | Standard KHR geometry with compacted BLAS and PBO2 cutouts. |

The unified preset enables the following boolean properties. Override a property with
`-Dprism.NAME=false` to isolate it.

| NAME | Scope |
| --- | --- |
| `pathMedia` | Trace tagged closed dielectric boundaries on eye and indirect paths. Disabling this retains the earlier direct glass connections. Realtime and reference always track media. |
| `extendedGlass` | Single planar reflection and two consecutive glass panes in the light, sky and volume estimators. Four-plane records fit up to 65,535 oriented supports per scene. Larger captures keep reflection and one refractive pair. |
| `gpuLightTree` | GPU Morton ordering, bottom-up light hierarchy and reverse emitter indices, once per renderer. Set false for CPU median splits. Traversal and density evaluation run on the GPU in both cases. |
| `hashedAlpha` | Blend adjacent scales of a stable capture-space hash with uniform threshold correction. Camera, emitter and shadow queries share the same pattern. |
| `bilinear` | Filter each material level in linear light with premultiplied alpha. Setting false keeps nearest texels and disables collaborative work sharing. Visibility coverage remains independent. |
| `rayCone` | Propagated ray footprint and linear-light MTL1 mipmaps. Opacity uses its own coverage control. |
| `coverageMips` | Filter cutout coverage by projected size when both hashed alpha and ray cones are active. Requesting static opacity micromaps keeps base-level alpha on both backends. |
| `solidAngle`, `warpProduct` | Solid-angle triangles with an optional receiver cosine warp. Small or nearly singular projections use the area branch. Both share a mixture with the emission texture distribution. |
| `eon`, `cltc` | Rough diffuse energy compensation and clipped cosine sampling with a uniform defensive lobe. Setting `cltc=false` uses cosine sampling of EON. |
| `skySampling` | Equal-solid-angle sky CDF, separate sun and moon disk sampling, optional portal proposals. Direct lighting and BSDF hits use complementary weights. |
| `atmosphere` | Spherical transmittance, multiple scattering and sky-view tables indexed by source elevation. Realtime and reference sample local air collisions. The other profiles use finite-segment aerial perspective. |

Optional `transport.properties` lives next to `scene.properties`. Portal coordinates are
capture-relative blocks. Each row contains one corner and two independent edge vectors.
The portal is a sampling hint and creates no geometry. Omit the entries when there is no
known aperture. The maximum is 64. Material numbers are zero-based MTL1 IDs.

```properties
seaLevel=63
roughness=0.6
material.7.roughness=0.85
material.7.scatterRadius=0.06
material.7.scatterWeight=0.5
apertureRadius=0.02
focusDistance=8
portals=1
portal.0=4 1 5, 2 0 0, 0 3 0
```

The optional [26.3 PBR archive](../native-section/PBR.md) supplies a tangent
normal, roughness, metallic fraction and linear RGB F0 at the albedo footprint.
Set `-Dprism.pbr=/path/to/library.zip` or store it as `materials.pbr.zip` in
the scene directory. The explicit path wins. A per-ID roughness replaces the
texture value. Global roughness applies to unmatched materials. Per-ID
scattering settings override the archive defaults in blocks.

For matching surfaces the transport shader combines GGX reflection with the
diffuse substrate. A pure conductor has zero diffuse reflectance. Light MIS,
replay and continuation use the same mixture density. The geometric normal
still defines visibility, offsets and conversions between area and solid
angle. RR receives the mapped normal, roughness, diffuse color and F0.
The material table gains two words per ID and each matched texel uses two
words per level. MTL1 sprites shared by different tints reuse a PBR mip chain
when their cutout policy matches.

Spectral transport is opt-in. Supply an sRGB RGB2Spec model as `srgb.coeff` (little-endian
SPEC format) or let the loader fit a small 12³ table per dominant channel. The observer
uses analytic CIE fits with a white-balanced daylight approximation. Diffuse
reflectance and F0 are reconstructed before EON and Fresnel evaluation.
Direct emitters, sky, sun, moon and surface continuation
are evaluated with the current wavelength packet. Light sources, atmosphere,
the SHaRC cache, VCM photon flux and glass filter inputs are RGB models.
There is no measured spectral material library.

## Realtime light transport

Add `-Dprism.transport=realtime` to the scene switch. Start with `samples=1`
in `scene.properties`. This selects the same camera and medium walk as
`reference` and keeps explicit planar light connections. Both profiles
override `prism.restir`, skip SHaRC and leave F2 VCM disabled. The default
without a transport switch remains `legacy`.

If the capture has no tagged optical surfaces, both walks omit boundary
tracking and explicit glass proposals. They still sample the same height
fog and cloud free flights. Straight shadow connections use the same near
bound as the continued ray.

The realtime path has a **light sampling budget per vertex**. When the
celestial disks can contribute, the first scattering vertex reserves
one draw for them. It also draws one of the available local and sky
families. Later vertices draw one family in total. A draw can fail or
require several visibility segments. The budget does not bound the total
ray count, path length or frame time.

The light tree and an estimate of sky and disk energy predict useful
families. A uniform component keeps every available family in the mixture.
The same probability is used on direct samples and on continued paths that
hit a light or escape. The per-path Sobol base point is reused across
depths with independently scrambled coordinates.

The current one-sided diffuse receiver can exclude a whole family before
drawing it. The realtime shader first checks whether any tagged optical
support can bend a path into the receiving hemisphere. If none can, it
tests the light tree bounds, both disk radii and the sky hemisphere.
An individual back-facing chord can still seed a refracted connection.
Volume phase functions keep full-sphere support. This culling assumes
the opaque receiver cannot transmit light through its back face.

### Directional feedback

With `-Dprism.guiding=true` (the realtime default), the first surface
vertex looks up the previous dispatch's proposal by block, dominant face
and active medium. Each cell contains eight directional masses, a key,
a count and the relative returns of local and sky lighting. The direction
bins divide the cosine-weighted hemisphere into four azimuth sectors and
two bands of equal projected area. The same mixture of guided and natural
BSDF PDFs weights NEE and continuation. At least 37.5% of the probability
stays with the BSDF sampler.

At most one first sample per 4×4 pixel tile contributes training data. The
suffix after primary direct lighting trains the directional distribution.
Quantization and bounded training weights affect future choices only. A
key mismatch falls back to the ordinary proposal. The two banks use up
to `2 × 65536 × 48` bytes (6 MiB) per renderer within `prism.historyMiB`.
The write bank is cleared before rendering. No current-frame atomics are
read as a proposal. Camera cuts and sky resets ignore the old bank.
Async RR has separate banks for each renderer. Set `-Dprism.guiding=false`
to disable this feedback. Reference mode never reads it.

### Specular path densities

An exterior connection chooses a straight chord or a planar reflection.
The latter has probability 1/16 when extended glass is available. Its
plane CDF mixes area weighting (75%) and uniform selection (25%).
Outside the optical bounds a chord uses an any-hit shadow ray. Inside
the bounds the closest intersection either blocks the chord or seeds
a refractive pair. A second pair can be added when the support IDs fit.
The solver uses a bracketed Newton step for parallel slabs and propagates
ray differentials through the general planar chain.

For a solved chain let `p` denote the light family probability, `m` the
discrete connection probability, `q` the conditional endpoint density and
`F` the product of the sampled Fresnel event probabilities. Let `J` be
the endpoint area or outgoing solid angle per unit incident solid angle.
The power heuristic compares `p m q J / F` with the BSDF or phase PDF.
This is equivalent to comparing `p m q J` with the continuation PDF
times `F`. Physical attenuation is applied separately. A continued ray
must reproduce the same selected supports, solution and visibility for
the competing density to be nonzero. The sky dome and disks have distinct
PDFs even when they share the same connection. Arbitrary caustics can
still have high variance.

### Reconstruction

Only the full realtime client with tagged optical geometry publishes the
optional specular motion field. Set `-Dprism.opticalMotion=false` to omit
it. When unused, realtime skips the RG16F allocation and write (four bytes
per render pixel before image alignment). The first physical
depth remains available to the host for ordinary camera motion. The
specular field uses current-to-previous NDC displacement in RG16F.
The diagnostic witness keeps first-surface motion in pixels.

During camera translation the guide follows the dominant smooth branch at
the reference IOR for up to four interfaces. A single mirror uses the
reflected virtual point. Other stationary finite endpoints use a two-variable
Newton solve from the previous eye. A sky endpoint retains its direction.
If the previous ray leaves the recorded triangles, switches dominant lobe,
or fails to converge, the guide falls back to the front surface. A pinhole
color sample with matching outgoing directions can reuse the first two
guide intersections. Lens samples always trace their own rays.

This is one motion field for static supports. It does not track object
animation or separate overlapping reflection and transmission histories.
Refraction in the specular field is a reconstruction heuristic. Guide
choices never select Fresnel branches in the radiance estimator. The
standalone client allocates no RR images and skips this work entirely.

### Standalone progressive accumulation

With the standalone JAR, `-Dprism.accumulate=true` retains a running
linear RGB mean per pixel before clipping and tone mapping. It defaults
to on for `reference` and off for `realtime`. The full client leaves
reconstruction to RR. Use the same accumulation setting when comparing
the two profiles.

Each pixel uses three FP32 values and a frame count. Frames have equal
sample counts. The weight of each new finite frame is 1/n, with n limited
to 2²⁴. A change of camera position, orientation, field of view, resolution,
sample count, cloud altitude or drift, sky intensity, moon phase or packed
orbit angles starts a new mean. Moving the camera never reprojects color
from the previous view. World time can change the light even when the
camera is still. For a fixed sun, set `-Dprism.celestial=false`.

The 16 bytes per pixel share the storage buffer with the proposal banks.
If the remaining `prism.historyMiB` budget or device range is too small,
the renderer keeps normal per-frame output. The `PRISM_ACCUMULATION`
log line reports the effective allocation.

## Path length and reference mode

The unified and wavefront presets share these defaults.

| JVM property after `-Dprism.` | Default | Meaning |
| --- | --- | --- |
| `maxBounces` | 6 | Number of continuations from surfaces and volume collisions, from 2 through 64. The final vertex still samples lights. |
| `rouletteStart` | 3 | First continuation subject to Russian roulette, from 2 through 65. A value above a finite budget disables roulette for that budget. |
| `maxInterfaces` | 16 | Smooth reflections or refractions per leg, from 1 through 64. Equal-index crossings consume no budget. |

Russian roulette uses the largest active throughput channel and removes the
reversible radiance scaling from refraction. Survivors divide by their
survival probability. Straight emitter, sky and celestial disk samples share
complementary MIS weights with direction sampling. Discrete Fresnel choices
are separate from the continuous direction PDF.

Realtime and reference rely on roulette for both path lengths by default.
They use the same ranges above for explicit caps, which can truncate energy.
Roulette starts at continuation 2 in realtime and 3 in reference. A lossless
total-internal-reflection orbit can terminate by roulette as well.

For an independent comparison use `-Dprism.transport=reference` with the same
scene, exposure, sampling count, lens and spectral settings. It samples
each available light family at air vertices and straight local connections
inside closed media. Specular paths reach light sources by continuation.
Both volume walks omit the loaded-terrain fade and sample ground fog and
cloud scattering. The older interactive profiles keep single-scatter fog.
All profiles retain captured geometry, texture filtering, optional diffusion
and the display path. Tone mapping, output range limits and any reconstruction
affect the displayed result. No frame time, convergence comparison or
whole-scene physical accuracy has been established for these new profiles.

## Optical volumes

The glass word in `materials.mtl` or the matching `fog-optics.bin` provides
the refractive index and linear RGB transmittance for one block. Only
tagged triangles form optical boundaries. Use closed meshes with outward
winding. A name such as water or ice alone creates no volume. Covered
paint on a cutout remains a surface. Untagged surfaces need no new data.

A ray from outside the capture initializes camera membership on first use
and whenever the eye moves. Rotation alone preserves membership in static
geometry. Lens samples across an interface get their own initialization.
The camera stack uses 16 bytes at the end of binding 11. Its first word
holds the active medium. The other three pack one-based material IDs using
`b = max(4, bitLength(materialCount))` bits each. Capacity is
`1 + 3 × floor(32 / b)`, for example 13 layers with 255 materials or
7 layers with 4095. See `PRISM_MEDIA` for each capture. An overlap beyond
that capacity terminates the path. The largest
signed priority wins, with more recent entries winning ties. Opposite
faces of touching blocks are resolved together. Matching optical properties,
priorities and density fields identify a continuous medium across sprite
IDs. Use the same settings on every face. A reflection, including total
internal reflection, keeps the incoming layers.

These optional `transport.properties` entries illustrate a tagged volume
with zero-based MTL1 ID 7.

```properties
medium.7.priority=2
medium.7.scattering=0.06
medium.7.anisotropy=0.7
medium.7.abbeNumber=58
```

Each setting defaults to zero. Scattering is a scalar coefficient per
block at unit density, from 0 to 10000. Zero leaves absorption alone.
Henyey–Greenstein anisotropy ranges from −0.99 through 0.99. Positive
values favor forward scattering. A sampled free flight accounts for
out-scattering through survival. Light connections include it explicitly.
Both raise the unit transmittance to the integrated density along the
segment. A path can scatter repeatedly and exit at another position.

In spectral mode, a positive Abbe number (1 through 10000) fits a two-term
Cauchy curve to the captured d-line index and the
[F and C line separation](https://media.schott.com/api/public/content/aaa572afd854434fb7b3faa4bc46103f?v=c0f4fa52#page=2).
The first dispersive interface keeps the uniformly sampled hero wavelength
and compensates for dropping its three companions once. Camera paths and
planar light connections use the same wavelength for geometry and absorption.
RGB rendering uses the captured index directly.

For varying particle concentrations, add a raw density field to that
medium. This example needs exactly 16384 bytes beside the scene file.

```properties
medium.7.densityFile=pool.raw
medium.7.densitySize=32 16 32
medium.7.densityOrigin=-4 0 -4
medium.7.densityCellSize=0.25
```

Size and origin use XYZ order. The origin is the minimum corner in
capture-relative blocks. Cell size defaults to one block. Consecutive
unsigned bytes advance along X, then Y, then Z. Values 0 and 255 mean
zero and unit density. The field is zero outside the grid. With no file,
density is uniformly one. A voxel traversal integrates the piecewise
constant field for free flights and shadow segments. Density scales
absorption and scattering while the host medium retains its refractive index.

An interior vertex samples visible local lights and, with a single layer,
can connect to a light or the sky through one smooth exit. Exterior planar
proposals cover reflections and one or two panes. Unified and wavefront
assign a matching connection to the explicit strategy. Realtime combines
the two strategies using the light and continuation densities above.
Nested, internally reflected and unsolved chains stay on the traced path.
These can be noisy, especially for small lights. Reference reaches all
such chains by continuation.

## Sun, moon and cloud visibility

The renderer reads the current frame's sun angle, moon angle and Minecraft
moon phase for Overworld skies. `-Dprism.moonPhase=auto` follows the world.
An explicit [phase name](WINDOWS.md#sun-moon-and-clouds) overrides only the phase.
`-Dprism.celestial=false` restores the fixed capture sun. Non-Overworld
skyboxes keep the fixed source. The scene's `skyScale` multiplies all sky
and celestial contributions, independently of the local emitters.

The illuminated fraction is `(1 + cos(phase angle)) / 2`. Compressing each
chord of a uniform equal-area disk toward the waxing or waning limb gives
uniform samples on that region. Camera rays see the same shape. The direct
estimator divides by the mixture density of the two disks. A new moon
has no disk samples or moonlit sky, while the night retains a small airglow.
`moonStrength` (default 0.015) scales the full moon's integrated irradiance.
`moonRadiusDegrees` (default 1.25) controls angular radius independently.
The defaults are artistic. Cloud density affects transmittance along each
traced segment. It never changes the phase, source power or disk PDF.

Realtime and reference draw competing free flights in the height fog,
captured voxel clouds and local clear air. The first event wins. The fog
uses an analytic column integral and its inverse. Both cloud free flights
and shadow transmittance use a two-axis DDA over the periodic texture.
The entry cell depends on the direction at an exact face. Corner crossings
advance both axes. The layer is four blocks high with 12-block horizontal
cells and a range of 1728 blocks per segment. The assumed single-scattering albedo and Henyey–Greenstein
anisotropy are 0.86 and 0.37 for near-ground fog, 1 and 0.82 for clouds.
Finite connections use the same extinction fields. An escape uses the
clear sky after surviving the local media.

### Local air and the distant sky

With `atmosphere=true`, the two walks sample air molecules and aerosols
inside the bounds of the captured mesh and outermost far terrain tile.
The box includes a one-block margin for surface offsets and stops at
10 km above sea level, where the planetary ozone profile starts. Local
height is planar. Density is constant below sea level and falls exponentially
above it with scale heights of 8 km and 1.2 km. One block is one meter.
The two columns use the same analytic integral and inverse as height fog.

Rayleigh scattering uses the normalized phase function 3(1 + cos² θ)/(16π).
The free flight selects one RGB coefficient with equal probability. Each
channel divides its survival or collision density by the corresponding
mixture average. The spectral walk uses the same proposal and evaluates
the target with a λ⁻⁴ law calibrated at 550 nm. Aerosols have a scalar
extinction of 0.00444 per km at sea level, single-scattering albedo 0.9
and a Henyey–Greenstein phase function with g = 0.8.

Air events use the same visibility queries, scene lights and subsequent
bounces as other volume events. The finite path no longer adds an
unoccluded clear-sky source. Explicit light connections integrate both
extinctions. For distant sources the planetary lookup starts at the local
box exit, or at the receiver when the ray misses the box. The far sky
still approximates the external atmosphere. Low sample counts can produce
noise in thin air and around strongly forward-scattering volumes.

The atmosphere stores a clear-sky response to unit irradiance for six
observer altitudes and 19 source elevations, with denser spacing near the
horizon. Both sources use the same table in their own azimuth frames.
The sky proposal interpolates ground-level CDFs and mixes the sources by
estimated energy. Its uniform component retains support for clouds.
In the older profiles the short aerial segments share one extinction
integral for both sources. An abrupt change of more than one degree, a disk center crossing
the horizon or a phase change invalidates lighting history in each renderer
slot. `PRISM_CELESTIAL` reports the selected phase and orbit angles in radians.

## Combined lighting

`-Dprism.transport=unified -Dprism.restir=combined` is the main integration path.
Use `samples=1` first. The first sample uses the reservoirs, and additional samples
trace independent paths. On a scattering material every extra camera sample
chooses surface or diffusion with the configured probability. `PRISM_PASSES` reports effective shader defines. This
path targets frozen PBM1 scenes. Every reuse decision assumes that mesh indices,
material numbers and the coordinate origin stay fixed for the entire dispatch stream.

The visibility pass writes primitive ID, barycentrics and material color at camera
resolution. The frame starts with 32 bytes per pixel, or 64 with adaptive sampling
or neural training. With local emitters, NEE-AT adds eight bytes per pixel, 32 bytes per 8×8 tile
and one counter per light tree node. Each renderer also owns its own light grid, world hash and two
history banks. The two banks use 128 bytes for camera data and 32 bytes
per tile for each active record. A scene with local emitters and the default
combined options uses 384 bytes per tile before adding any optical or
subsurface records. Enabling all features takes 480 bytes per tile.
The optional same-frame candidate pass adds 96 bytes per tile. `-Dprism.historyMiB=272`
limits those banks. Tile widths grow in powers of two from 1 to 16 to respect
that limit and the storage descriptor limit. Adaptive sampling starts at width 2.
Exceeding the device limit for a single storage buffer fails initialization with
the requested byte count. Async RR uses two renderers.

| JVM property after `-Dprism.` | Default | Effect in combined mode |
| --- | --- | --- |
| `regir` | `grid` | `grid` uses 16³ cells of four blocks per axis. `onion` uses 16 logarithmic shells with 16×16 angular bins. Both draw four reservoirs per cell with eight trials each. `off` uses the light tree directly. |
| `di`, `gi`, `pt` | true | DI re-evaluates emitter points, GI reconnects secondary endpoints with a visibility and footprint test, PT replays a packed 16-byte prefix and suffix record. Reprojection uses a reciprocal neighbor pair. Duplicate PT lineages receive lower mass. |
| `spatial` | true | Supply current-frame DI, GI and PT proposals from reciprocal tile pairs. When disabled, both neighbor and temporal sources use the preceding bank. |
| `disocclusion` | true | With `spatial` enabled, replace a rejected temporal DI/GI/PT source with one compatible current-frame neighbor distinct from the reciprocal pair. |
| `colorTarget` | true | Use RMS over RGB when selecting surface light and path candidates. False restores luminance weights. |
| `jointPT` | true | When DI and PT are on, use one direct stratum and one continued path to populate a shared PT reservoir. With no local lights, use continuation alone. Set false to keep DI and PT separate. |
| `conditional` | true | Integrates reused suffixes with the current receiver's prefix. |
| `worldReservoirs` | true | Adds direct and path candidates from a persistent, double-buffered world-space hash with half-block cells. Entries expire after 32 frame indices. |
| `guiding`, `neeAT` | true | Fit three directional lobes to resampled paths per world cell. Adaptive NEE combines the ordinary light tree with a global contribution histogram and four reprojected local picks per 8×8 tile. Both mixtures retain the original proposal in their PDFs. |
| `volumeReuse`, `sms` | true | Reuse local, sun or moon disk and sky fog samples. On optical scenes, SMS stores ordered interface IDs for both local and distant surface connections. Glass requires tagged MTL1 optics or a matching `fog-optics.bin`. The default manifold solver handles planar reflections and up to two disjoint pairs of smooth refractive interfaces. |
| `temporalGradient` | true | Re-shades one representative with a common seed, rejects rapidly changing history and controls the sparse shading probability. |
| `collaborative` | true | Up to 16 lanes share the decoded texels for a 4×4, 8×2 or 2×8 footprint during primary visibility. A smaller group can share a 2×2 footprint. Partial groups and incompatible materials use the same bilinear filter independently. |
| `area` | false | Selects film and lens coordinates jointly. `apertureRadius` and `focusDistance` use blocks. A radius of zero keeps film antialiasing and a pinhole lens. |
| `sss` | true | Enabled only on materials with positive `scatterRadius` in blocks. Probes sample three projection axes and stay on same-material triangles connected by matching edges. Temporal and spatial reservoirs replay the probe. `scatterWeight` ranges from 0 to 1 and defaults to 0.5. |
| `mcmc` | false | Applies a Metropolis step to the full PT selection, including on the first frame. Moves wrap the two prefix coordinates or XOR the suffix seed. Joint PT can also switch between direct and continued paths. The pixel averages both accepted and rejected outcomes by their probabilities. The reservoir and guide follow one realized outcome. |
| `twoLevel` | false | Uses eight cheap evaluations of cached incident radiance and a paired correction from the traced path. Adds 4 MiB per renderer. |
| `adaptive` | false | Traces less than one full shading sample per pixel in stable regions. Reprojects the last shading result for skipped pixels. Camera visibility, depth, motion and material guides remain full rate when RR is installed. Standalone keeps the full V-buffer. |
| `maxReuseFrames` | 8 | Maximum consecutive skipped dispatches per reprojected pixel, from 0 to 255. Zero forces fresh shading. |
| `neural` | follows `adaptive` | Trains a 6–8–1 network online on observed residuals. With `adaptive=true` this estimates the refresh probability. Set `neural=false` for the analytic budget alone. |

[Two-level Monte Carlo](https://doi.org/10.1111/cgf.70050) uses a directional
RGB approximation of incoming light. Each half-block cell maintains six
signed-axis averages and estimates the correlation between the prediction
and the full transport estimate. The shader uses the preceding bank for
both the eight cosine samples and the paired prediction on the actual
BSDF or guided ray. Proposal densities are evaluated separately. The
current sample trains the next bank. Empty cells and nonpositive estimated
covariance leave the full estimate unchanged. This model works independently
of the sparse sampling network, world reservoir reuse and SHaRC.

Area ReSTIR transports a sample between frames using the depth of the
pinhole hit. At each sampled aperture position the thin-lens projection
provides a shift on a 16-bit film grid. The shift wraps without clipping
or collapsing bins. Wavefront shading reuses the selected camera hit
across compute and ray generation.

The gradient pilot rotates seeds on staggered tile phases. Each renderer
tracks its own last camera and lighting, including in alternating RR slots.
A large camera jump, direction change, lens change or sky change invalidates
its history. Sparse pixels reject changes of triangle side and store the
number of skipped dispatches with the color, without another image plane.

Fog uses two independent reservoirs. One stores a local light and its ordered
interface tuple. The other selects between stratified disk and sky scattering,
including the sampled distance along the view ray. For both, the optical
median of the current ray projects into the previous camera. Surfaces
occluding that position reject the corresponding history tile. The physical
medium stays separate from the fade at the boundary of loaded terrain.

In scenes with optical supports, the surface SMS pass resamples a sun or moon
disk direction and a sky proposal jointly, even when PBE1 has no emitters.
A 16-byte sample holds a seed, its disk or sky tag, age, up to four ordered
plane IDs and a weight. At the receiving pixel the shader remaps the
sky and portal sample and solves the reflection or refraction again. Straight
sky connections still share MIS with BSDF continuations. With `sms=false`
local DI keeps the emitter endpoint, marginalizes the old interface choice
and draws a new connection. Distant directions then use independent samples.

The same-frame pass publishes immutable candidates before any strip starts.
A pinhole tile leader shares its first direct proposal and secondary
intersection with final shading. It tests its cross edge once for both
leaders' GI weights. With a sampled lens or a different receiver, the
consumer checks the edge independently. The joint path proposal uses a
cheap directional estimate to choose its tag and replays the selected
sample at full fidelity on the receiving path. After a disocclusion the
fallback scans at most eight current tile headers, accepting by normal
and depth only. A fallback GI source uses its own origin and visibility
checks. Only the reciprocal pair shares the precomputed cross edge.

The PT record holds two 32-bit seeds, a float weight and one word for the
direct/indirect tag, age, effective count and sample origin. Each origin
has eight saturating age counters in a 4-byte word per bank and stratum.
Same-frame reuse keeps the original tile ID. Reactivated world cells and
accepted mutations use separate ranges so they cannot collide with fresh
tile samples. Joint PT shares its first light draw with DI. GI and conditional
suffix estimates are paired with DI before averaging complete estimates
so the direct term is counted once. A light draw never trains the BSDF guide.

GI stores the secondary triangle, barycentrics and outgoing RGB radiance separately
from the first segment. Reconnection validates the new edge and re-evaluates fog
and atmosphere. Under hashed alpha the reverse check uses the previous eye
and field of view for both the endpoint and intervening cutouts. Direct
reservoirs retain valid area samples even when the current footprint
rejects the emitter. Rough surfaces reuse radiance for at most two shifts and only
within about 5.7 degrees. Emissive hits and wavelength packets require replay.
Conditional candidates regenerate the suffix from the same first intersection.

These are renderer-specific implementations. Replayed paths can add multiple
traversals per pixel. Sparse reconstruction, temporal feedback, bounded reuse,
diffusion and cache truncation are approximations. A lower shading rate does
not guarantee lower frame times.

## Wavefront scheduling

`-Dprism.transport=wavefront -Dprism.restir=combined` keeps the same visibility,
camera proposal, random streams and reuse passes. The new indirect sample at
each shaded pixel advances by one segment at a time on compute. Each bounce
compacts survivors, sorts 24 directional bins and classifies shading work.
At the first optical boundary the general shader finishes that path locally
so the queue can keep its compact air-only state. Replays,
additional independent camera samples and the final combination stay in the
consumer shader. It can use SER with `-Dprism.rt.clustered=false
-Dprism.rt.partitioned=false -Dprism.rt.dispatch=ser` on supported devices.

`PRISM_WAVEFRONT` reports the actual strip height, slot capacity and worker limit.
A strip is finished before reusing its storage. Commands use GPU-written indirect
dispatch sizes, including zero for empty queues. No CPU readback is needed.

| JVM property after `-Dprism.` | Default | Effect |
| --- | --- | --- |
| `waveMiB` | 64 | Maximum temporary queue and state storage per renderer. Must fit at least eight scanlines or the entire image for shorter targets. |
| `waveGroups` | 1024 | Upper bound on workgroups per indirect dispatch. The GPU dispatches fewer groups when there are fewer active batches. |
| `persistentThreads` | true | Each workgroup starts with 64 rays, then claims batches of 64 from a finite queue. Tracing and each material class have separate queue heads. Set false for fixed strides. |
| `halfState` | true | Pack throughput in FP16 and the previous normal into two signed 16-bit coordinates. Positions, directions, PDFs, footprint and accumulated radiance stay FP32. |
| `subgroupQueue` | true | One reservation per participating subgroup, with histogram and scatter cursor updates grouped by bin. Unsupported devices use per-path atomics. |
| `raySort` | true | Sort by octant and dominant axis before intersection. |
| `materialShaders` | true | Launch separate Lambert, rough diffuse and general shaders. The general queue handles PBR surfaces, emissive hits, misses and far terrain. Set false to use a single general shader. |

The [persistent workers](https://research.nvidia.com/publication/2009-08_understanding-efficiency-ray-traversal-gpus)
claim work only after the previous dispatch has finalized the queue length.
They do not wait for other groups. When the queue fits in a single batch per
group, the shader skips the shared claim and its atomic operation.

Queue ballots run at workgroup-uniform points even for partial batches
and paths that have terminated. This keeps leader election and broadcast
together under [Vulkan reconvergence rules](https://docs.vulkan.org/guide/latest/extensions/VK_KHR_shader_subgroup_uniform_control_flow.html).

## Spatially hashed radiance cache

For optional SHaRC, obtain the [pinned NVIDIA SDK](https://github.com/NVIDIA-RTX/SHARC/tree/4e21b585c33c83d723ca9a1e11bbb1090d145793)
under its license. Launch with `-Dprism.sharc=true -Dprism.sharc.sdk=C:\SDK\SHARC`.
The directory must contain `include\SharcCommon.h` and its companion headers.
The loader checks the five header hashes after normalizing line endings. The SDK
is external to the JAR. Missing SDK data, device support or descriptor space
leaves ordinary paths active. If cache allocation or a cache shader fails,
the renderer frees the partial resources and retries the same traversal
and dispatch without SHaRC. A lost Vulkan device still stops rendering.

The renderer updates one independent path per 5×5 block, resolves entries, and
queries the cache on sufficiently long, non-emitting opaque secondary hits.
Optical boundaries and vertices inside a medium bypass the cache. Camera
samples starting in a medium or hitting an optical boundary also bypass
the air-side surface reservoirs.
`-Dprism.sharc.log2=18` selects 2¹⁸ slots, adjustable from 16 through 23.
The cache resets at camera cuts and large lighting changes and uses synchronous RR.
Look for `PRISM_SHARC_INIT`, `PRISM_SHARC_RESET` or `PRISM_SHARC_DISABLED`.

## F2 screenshots

The normal Minecraft screenshot key (F2 by default) uses [vertex connection and
merging](https://www.iliyan.com/publications/VertexMerging/) in the unified and
wavefront profiles. Set `-Dprism.f2Vcm=false` for an ordinary framebuffer capture.
Legacy launches can opt in with `-Dprism.f2Vcm=true`. The hook runs only after
Minecraft matches the screenshot key, including a remapped key. The panorama
command and all direct calls to `Screenshot.grab` keep their original behavior.

The last native frame supplies the frozen camera pose, sun and moon angles,
lunar phase and cloud parameters for every iteration of the capture.
By default each following frame builds a photon map and advances the entire
image by one sample. For expensive captures, split the camera work across
frames with `-Dprism.f2Rows=256`. All strips in a sample share one photon
map, merge radius and sample index. The final image goes
to a dedicated texture, then through Minecraft's normal screenshot filename,
PNG encoder and chat notification. This captures the native scene, without
HUD, post-processing, DLSS, debug overlays or temporal history. It uses the
native tone curve and the configured film and lens even when Area ReSTIR is off.
Keep the world and render target active until saving finishes. Leaving the
scene, changing renderer or resizing cancels pending captures with a message.

| JVM property after `-Dprism.` | Default | Meaning |
| --- | --- | --- |
| `f2Samples` | 16 | Camera iterations, from 1 through 4096. |
| `f2Rows` | 0 | Camera rows per frame. Zero takes the full image, positive values round down to a multiple of 8 with a minimum of 8. |
| `f2LightLog2` | 17 | Base-2 exponent for the number of emitted light paths per iteration, from 10 through 20. |
| `f2Radius` | 0.125 | Initial merging radius in blocks, from 0.001 through 4. The radius shrinks with the iteration number. |
| `f2MergeLimit` | 32 | Maximum photon draws per neighboring hash bucket, from 1 through 1024. |

Light paths start at PBE1 emitters, the sun, the lit moon or the sky. With both
local and distant lights, each group receives half the paths in expectation.
With sky sampling disabled, only active disks supply distant paths. A uniform
disk perpendicular to the sampled direction launches parallel rays toward
a sphere of radius 64 blocks centered at the frozen camera. Visibility at
the first vertex includes occluders beyond the launch disk. Distant vertices
outside the sphere stay with the eye estimator. Sky launches use the dome
CDF, while the eye proposal still includes the portals.

Each path stores a surface vertex for connection and a second hit for merging.
Light paths sample the base level of the BSDF. Reverse density evaluation
uses the same level and the photon record stores the actual sampled PDF.
The camera path supplies the texture footprint and, in spectral mode, the
wavelengths at both vertices. The power heuristic accounts for ordinary
direct lighting, emitter hits and sky escapes where the strategies overlap.
A count, two-level prefix sum and scatter pass build a compact list of
all photon arrivals. Small buckets are evaluated in full. Larger buckets use
a stratified subset weighted by the inverse sampling fraction. Merging checks
actual cell coordinates after hashing, uses a finite disk and rejects mismatched
normals and layers. The approximation can blur thin edges. In-scattered fog
and specular connections stay on the eye paths. An immersed emitter stays
with the eye estimator. Scattering materials sample
a fresh surface or diffusion path per iteration.
The screenshot renderer borrows immutable scene buffers, owns its FP32 accumulation buffer and photon
map, and releases them after the graphics fence for the final readback.

## Static geometry

Both `prism.rt.compact` and `prism.rt.opacity` select conventional KHR triangle BLAS/TLAS
in place of the default CLAS/PTLAS request. Compaction waits for the renderer's build
fence, repacks pages with smaller total storage, rebuilds the TLAS and retires
the old pages on the copy frame's fence. Adjacent BLAS share buffers with
256-byte aligned offsets. Compaction copies at most one batch of pages per
completed graphics fence. Set `-Dprism.rt.compactMiB=64` to bound destination
storage per batch in MiB. An individual BLAS too large for this budget keeps
its original storage. Look for `PRISM_BLAS_COMPACT` and `remaining=0`.
This uses synchronous RR. Static build inputs are released after the build
fence and scratch storage after the final copy fence.

For OMM run `python prepare_ray_layout.py CAPTURE_DIR CLEAN_SCENE_DIR --opacity-level 5`
using the original section packets and a scene copy without ray metadata. This generates
`native-opacity.bin` together with its hash in `ray-layout.properties`. PBO2 keeps
fractional texels unknown. Optics sidecars can override an opaque material, so all
glass indices are forced to unknown during upload. The renderer uses
[EXT](https://docs.vulkan.org/refpages/latest/refpages/source/VK_EXT_opacity_micromap.html)
when available. KHR-only devices use the
[ray query execution mode](https://docs.vulkan.org/spec/latest/chapters/raytraversal.html)
in all traversal shaders. Missing or unsuitable OMM data, unsupported shader
compilers and unavailable device features leave ordinary shader coverage active. Check `PRISM_RT_OPACITY_MICROMAP` and
`PRISM_OMM_DISABLED`.

## Implementation references

- [Manifold next event estimation](https://doi.org/10.1111/cgf.12681), [specular manifold sampling](https://rgl.epfl.ch/publications/Zeltner2020Specular) and [practical path guiding](https://doi.org/10.1111/cgf.13227)
- [Streamline RR motion inputs](https://github.com/NVIDIA-RTX/Streamline/blob/main/docs/ProgrammingGuideDLSS_RR.md) and [mc-dlss guide contract](https://github.com/snowmii/mc-dlss/blob/d2ca18c8f587a451ec4c4c2dbb9f3c5f7b689ed1/src/main/kotlin/me/snowmii/dlss/api/RayReconstruction.kt)
- [Dielectric scattering](https://pbr-book.org/4ed/Reflection_Models/Dielectric_BSDF), [transmittance](https://pbr-book.org/4ed/Volume_Scattering/Transmittance) and [volume path integration](https://pbr-book.org/4ed/Light_Transport_II_Volume_Rendering/Volume_Scattering_Integrators)
- [Vulkan acceleration structures](https://docs.vulkan.org/spec/latest/chapters/accelstructures.html) and [four-state opacity micromaps](https://docs.vulkan.org/features/latest/features/proposals/VK_KHR_opacity_micromap.html)
- [Hashed alpha testing](https://casual-effects.com/research/Wyman2017Hashed/Wyman2017Hashed.pdf)
- [Triangle solid angle](https://pbr-book.org/4ed/Shapes/Triangle_Meshes) and [product warps](https://doi.org/10.1111/cgf.14060)
- [EON and CLTC](https://jcgt.org/published/0014/01/06/), including the published fit coefficients
- [Microfacet reflection and Smith masking](https://pbr-book.org/4ed/Reflection_Models/Roughness_Using_Microfacet_Theory) and [GGX visible-normal sampling](https://jcgt.org/published/0007/04/01/)
- [Hillaire atmosphere](https://doi.org/10.1111/cgf.14050), [RGB2Spec](https://github.com/mitsuba-renderer/rgb2spec) and [analytic observer](https://jcgt.org/published/0002/02/01/)
- [Adaptive NEE feedback in RTXPT](https://github.com/NVIDIA-RTX/RTXPT/blob/main/Docs/Design.md)
- [Enhanced ReSTIR PT](https://research.nvidia.com/labs/rtr/publication/lin2026restirptenhanced/), [path guiding](https://research.nvidia.com/labs/rtr/publication/zeng2025restirpg/) and [conditional reuse](https://research.nvidia.com/labs/rtr/publication/kettunen2023conditional/)
- [Area ReSTIR](https://research.nvidia.com/publication/2024-07_area-restir-resampling-real-time-defocus-and-antialiasing), [path mutations](https://research.nvidia.com/labs/prl/sawhney2024decorrelating/restirmcmc2024.pdf) and [subsurface scattering](https://cg.ivd.kit.edu/publications/2024/restir-sss/restir-sss.pdf)
- [Specular partitions](https://research.nvidia.com/labs/rtr/publication/hong2025partition/), [collaborative texture filtering](https://research.nvidia.com/labs/rtr/publication/akeninemoller2025collaborative/) and [SHaRC integration](https://github.com/NVIDIA-RTX/SHARC/blob/4e21b585c33c83d723ca9a1e11bbb1090d145793/docs/Integration.md)
