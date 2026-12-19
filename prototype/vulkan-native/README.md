# Native textured Vulkan renderer (Fabric 26.3)

Use one native JAR in a Fabric 26.3 instance without the voxel prototype.
The renderer is inactive until you set the native scene flag. Both profiles run on Java 25.

## Build

Use JDK 25 and a Kotlin compiler with JVM 25 support (tested with Kotlin 2.4.10).
Set `KOTLIN_HOME` to the compiler directory containing `bin`, `lib`, and `license`.
Set `PRISM_CLASSPATH` to the named Minecraft 26.3 runtime classpath with explicit
JAR paths for LWJGL (including Vulkan and shaderc), JOML, Mixin, and Fabric Loader.
Run the command for your profile from this directory. Both scripts compile the
Kotlin sources first, then use `javac` for the two static Vulkan Mixin handlers.
The completed JAR goes in `build/`.

| Profile | Windows | Bash | Additional requirements |
| --- | --- | --- | --- |
| Native display | `.\build.ps1 -Standalone` | `bash build.sh --standalone` | No RR bindings. The output goes directly to the Vulkan framebuffer. |
| Full | `.\build.ps1` | `bash build.sh` | Fabric Language Kotlin, the project's patched mc-dlss, nested Streamline JAR and Fabric Command API v2. |

The standalone JAR includes the Kotlin standard library. It omits DLSS, asynchronous RR, its guide buffers and Bloom.
The native transport, V-buffer, hardware geometry options, SHaRC integration
and F2 renderer are shared. See [Windows build instructions, launch options, and feature flags](WINDOWS.md).

## Scene files

Place the following files in one scene directory. No sample private world or SDK is bundled:
- geometry.pbm: native-section PBM1 geometry
- materials.mtl: matching MTL1 sprite/material payload
- materials.pbr.zip (optional): [vanilla 26.3 PBR maps](../native-section/PBR.md).
  Use `-Dprism.pbr=/path/to/materials.pbr.zip` to share a file across scenes.
- emission.pbe: matching PBE1 emission weights and texture. Supply the all-off PBE1 for
  a control; production-style PBE1 uses the global, not QA-radius-limited, triangle proposal.
- scene.properties: example below

    dimension=minecraft:overworld
    origin.x=0
    origin.y=0
    origin.z=0
    skyScale=1
    samples=1

Launch with -Dprism.native.scene=/path/to/scene.properties. Origins state which world-space
coordinate corresponds to (0,0,0) in the capture. The active game camera drives view and
projection; the scene is static and only enabled in the configured dimension. Replacing
whole world rendering and the hand means entities and held items are not expected in the
capture. Overworld skies follow the game’s sun, moon and eight lunar phases.
The cloud pattern stays fixed and filters each ray separately. Live weather
and geometry changes are outside this capture. Use `-Dprism.celestial=false`
for the fixed sun or see [sky settings](TRANSPORT.md#sun-moon-and-cloud-visibility).
The portable renderer keeps the Vulkan software BVH as a fallback.


## Windows transport profiles

For [realtime light transport](TRANSPORT.md#realtime-light-transport) use
`-Dprism.transport=realtime` with the existing scene switch. The independent
comparison profile is `-Dprism.transport=reference`. Both trace scattering in
height fog, voxel clouds and tagged closed media. Realtime adds a per-vertex
light sampling budget, directional feedback and specular path MIS. The
default remains `legacy`. See the [technique catalog](../../TECHNIQUES.md)
for scope and evidence.

## Hardware-first native traversal
The default `-Dprism.native.rays=auto` first tries Vulkan KHR ray query when the
logical device supports acceleration structures, buffer-device address and ray
queries, and the particular scene has matched native section and coplanar
metadata. Unsupported devices, old/invalid scene metadata or setup failures
use the previous compute BVH for the entire scene. `software` always selects it;
`hardware` strictly requires the device and metadata and fails instead of
silently falling back. A Vulkan device-loss error is not retried on the same
device. No alternate backend is selected per ray.

When preparing a private scene, run `python3 prepare_ray_layout.py CAPTURE_DIR SCENE_DIR`
with NumPy installed. The helper compares each ordered triangle to the exact
PBM1 stream and writes `sections.pbs`, `contacts.pbc`, `draw-ranks.pbr` and
`ray-layout.properties` alongside the scene. It does not change any model or
the source world; use a clean scene copy. The renderer validates all five
fingerprints, lengths and indices before hardware can use these tables.
With or without hardware, a valid metadata pack supplies the same stable
coplanar rule: use a visible cutout over solid when geometrically coincident,
else choose by captured order. No geometry is biased in depth. Hardware
cutout candidates still apply the identical sampled alpha test, and primary, secondary
and shadow/occlusion rays share traversal. The software path for older scenes
does not require supplemental data.

Each owner section has up to three BLAS instances, separating opaque solids,
cutouts and optical materials. They share a TLAS. Glass-only queries skip
the opaque group. Boolean shadow queries stop at the first accepted blocker.
Camera motion and target-size changes keep these acceleration structures;
scene or Vulkan-device replacement retires them. Upload, initialization and
AS build are not part of the shader traversal speed. This adapter is
static. See [acceleration options](ACCELERATION.md) for CLAS, PTLAS and SER. It does not contain Minecraft captures, proprietary
SDK files or driver binaries.

## Native light transport

The first camera hit supplies both path shading and the RR guides. A frame-wide
Halton (2, 3) offset is quantized to 16 bits per axis and sent to RR in pixel
units. Motion excludes jitter. Extra camera samples use separate rays. Light and
bounce draws use independently scrambled Sobol dimensions per depth. The solar
disk has an angular radius of about 0.27 degrees. Surface and medium lighting
share cloud and geometry visibility. The single-scatter fog estimator uses
an equiangular proposal for local lights. Realtime and reference instead
sample free flights from the integrated height profile and cloud field.

Existing PBM1, MTL1 and PBE1 captures work without repacking. The loader builds a
binary light tree and per-texture alias tables. Branch probabilities depend on
power, distance, receiver orientation and leaf orientation. A mixture with uniform
triangle sampling keeps support for degenerate UV charts. Samples outside the UV
triangle count as zero. BSDF hits evaluate the same density by walking up the tree.
Coplanar light samples must own the emitting texel under the camera contact rule.
Without contact metadata the legacy software traversal resolves the endpoint.

### Direct light and path resampling

Realtime and reference select their own estimators. The following reservoir
switches apply to the other transport profiles.

Choose a JVM option before launching the native renderer.

| Option | First camera sample per pixel |
| --- | --- |
| `-Dprism.restir=di` (legacy default) | Two fresh area-light proposals at the first surface and up to two reprojected proposals |
| `-Dprism.restir=realtime` (legacy only) | [Short paths with local emitter sampling](#scene-restir-real-time-sampling) and temporal reuse |
| `-Dprism.restir=scene` | Two fresh paths and up to two replays from the previous dispatch of this renderer |
| `-Dprism.restir=independent` | One independent path with the same lighting model as `scene` |
| `-Dprism.restir=fog` | Local fog resampling with approximate overhead sky visibility |
| `-Dprism.restir=combined` (unified default) | V-buffer, shared light proposals, surface, volume and path reservoirs |

Setting only the old `prism.fog.resampling` property selects `fog` for compatibility.
An explicit `prism.restir` takes precedence. Check the `PRISM_RESTIR` line for
the effective mode, history tile width and bytes per renderer.

DI stores a weighted selection from the fresh pair, its inverse source density,
normal and depth. One temporal and one adjacent tile from the previous bank can
contribute after reprojection. The current receiver reevaluates visibility, glass
connections and the complementary MIS density. Null proposals contribute zero.
History lasts one dispatch per renderer. Two banks use 64 bytes per tile plus
128 bytes per renderer. DI uses a 16×16×16 periodic rank pattern for selection.
Select `independent` to disable reuse while keeping the same light proposals.
Scenes with no PBE1 emitters automatically use independent sampling in DI mode.

The shared transport modes include sunlight and moonlight, PBE1 area lights, surface bounces,
sky and clouds on escape, and single scattering along each of up
to three segments. Outside `fog` mode the medium samples the upper sky hemisphere. Sunlight, moonlight and
local lighting can connect to a surface or fog point through smooth glass. A BSDF hit on an emitter through such glass is excluded from the straight
path estimate. Camera and ordinary continuation rays still use the
capture's opaque/cutout policy. The sky model and static scene limits above apply.

Matched PBR surfaces use normal mapping and GGX reflection alongside the
diffuse model. Unmatched frames retain the diffuse model. The `PRISM_PBR`
line reports MTL1 records matched at load time. Emission still comes from PBE1.

The optional `scene` mode uses random replay. All candidates share the current camera jitter
and first intersection. A stored seed regenerates the lighting and bounce choices
at the receiving pixel, including fresh visibility and refraction solves. A surface
must reproject to the same captured triangle at compatible depth. Misses reuse
only misses. One candidate comes from the reprojected tile and one from a random
cardinal neighbor in the same history bank. Additional camera samples are independent.
At equal camera sample counts, scene mode does more work than independent mode.

The current pixel selects by luminance. Only the fresh pair supplies next-frame
history. Its selection probability mixes in 1/8 uniform sampling so a dark path
can contribute at another pixel. Each replay carries the inverse selection
correction `1 / (2 * p)`. The receiver normalizes across the fresh pair and
accepted history groups, including valid groups with zero contribution.

Each async renderer keeps its own history banks. In `scene` mode they
need 32 bytes per tile plus 128 bytes for camera data. Tiles are 1×1 by default.
If the buffer would exceed `maxStorageBufferRange`, the renderer tries 2×2
tiles and then independent sampling.

### Scene ReSTIR real-time sampling

Use `-Dprism.restir=realtime` with `samples=1` in the scene properties.
Leave `prism.transport` unset or set it to `legacy`. This selects the dedicated
short-path kernel. It uses the captured albedo and a fixed sun direction. It
does not evaluate the PBR archive, distant terrain, SHaRC or the volume walk.
The full build supplies RR guides. The standalone build writes the display
image directly. If neither history tile size fits, the renderer still traces
a fresh path with reuse disabled.

For nested media and directional guiding, use `-Dprism.transport=realtime`
alone. Selecting both real-time estimators at once is an error.

For the measured KHR configuration, also set `-Dprism.native.rays=hardware`,
`-Dprism.rt.dispatch=compute`, `-Dprism.rt.clustered=false` and
`-Dprism.rt.partitioned=false`. Resolution, DLAA, ray reconstruction and
frame generation are host settings. This mode traces a fresh camera path
at every input pixel, writes RR guides in the full build and retains up to
three path segments. Workgroups permute complete 32×32 blocks for coherent
angular sampling. This changes neither coverage nor input resolution.

* A static Walker alias table samples the global PBE1 distribution. Where
  available, three quarters of draws use its restriction to the receiver's
  4-block cell and its 26 neighbors. The remaining draws retain global support.
  Each 8-byte entry packs two 16-bit emitter indices and one float threshold.
  A separate random draw tests that threshold so the fractional precision
  does not depend on the number of columns. Above 65,536 emitters, or if the
  table exceeds the device range or grid limits, sampling uses the global CDF.
* At the first surface, resample a fresh emitter triangle together with
  proposals from the reprojected pixel and a cardinal neighbor. Require the
  same oriented receiver triangle, draw new points on the emitters and
  evaluate visibility and glass for the selected point. Only fresh triangle
  proposals enter the next bank, including those dark at the current point.
  Both sides of direct-light MIS use the receiver's mixture PDF. A reused
  proposal is weighted by the ratio of receiver to source PDF during
  resampling. At one sample per pixel with 1×1 tiles,
  blend half of the reprojected diffuse lighting into the current estimate.
  This temporal filter may lag a change in lighting. Emission, surface color,
  direct sun and the camera segment's fog remain current.
* Apply extinction on every segment. Weight a single scattering segment by
  its interaction probability and path throughput, then sample local light,
  sun or sky with inverse probability compensation. The default split is
  1/2 local, 1/4 sun and 1/4 sky. If either the emitter table is empty or
  the sky is off, allocate all samples to the remaining light family.
  A local proposal uses a random neighborhood along the segment. The actual
  interaction distance still uses equiangular sampling.
* If every optical interface is axis-aligned with IOR above sqrt(2),
  perpendicular exits undergo total internal reflection. Use the parallel
  slab solution for the supported two-interface paths. Local light uses a
  scalar Newton solve with endpoint and visibility checks. Distant light
  reuses the two nearest interface hits along the refracted ray and checks
  both faces for coplanar blockers. Other captures keep the general solver.
  The camera still uses opaque and cutout geometry.

`PRISM_REALTIME` reports the extra table size in bytes and whether the parallel
glass specialization was selected. `PRISM_RESTIR` reports the history size.
The camera sample count does not limit the number of visibility rays.

## Geometry range and optional far fields

Camera, continuation and shadow rays cover the captured geometry without a
190-block cutoff. For additional static Overworld coverage set
`-Dprism.native.farField=/path/medium.pft,/path/far.pft`. A single PFT1 file
is also accepted. Multiplayer needs `-Dprism.far.serverSeed=<seed>`. The renderer
checks the seed and dimension. With multiple fields, supply nested square tiles
in increasing pitch order. The first must cover the native mesh's XZ bounds.
The native rectangle takes precedence, then each finer tile owns its footprint.
Use matching captures without holes inside that rectangle.

PFT1 stores a four-byte ASCII magic, little-endian int64 world seed, six int32
values (world X, world Z, pitch, cells per side, -64, 384), then twelve uint32
vertical occupancy words for each column in X-fast order. Pitch and cells are
powers of two. A height-range quadtree skips empty regions. These proxies use
height-based diffuse colors and fixed tile boundaries. Their resolution is set
by the supplied fields. They do not stream or synthesize missing chunks.
All geometry, lighting tables and fields together must fit the device's
`maxStorageBufferRange`. Depth beyond the host far plane saturates at the
minimum positive guide depth, so distant RR depth discrimination is limited.

## Fog lighting through windows

The native path samples sunlight, moonlight and PBE1 emitting texels along camera and
bounce segments. Sun, moon and sky strength follow the scene's `skyScale`. Local lights
use the captured emission map, including when `skyScale=0`. The loaded-terrain
fade acts behind the physical fog. Its density does not illuminate the fog.

Local-light candidates select a point on the emitter and an equiangular distance on
the view segment. The connector holds these endpoints fixed. Parallel windows use
a scalar Snell solve. Other pairs of smooth planar interfaces use a damped manifold
solve. An accepted connection must hit both real captured interfaces, pass the
frame and cutout checks on the bent path, and exit towards the emitting face.
The contribution includes the projected-area Jacobian, both Fresnel factors,
air attenuation and the RGB transmission raised to the glass path length in blocks.
Sunlight uses a directional endpoint and the corresponding solid-angle Jacobian.

In `fog` mode the first camera sample uses two fresh proposals and resamples the previous
dispatch's corresponding tile and one neighboring tile. Each 2×2 tile stores an
endpoint seed, an ordered interface pair and a weight. On reuse the shader replays
the light sample, maps the medium distance onto the current segment, solves the
connection again and reevaluates its visibility and weight. Remaining camera samples
and indirect rays use independent proposals. Set `-Dprism.fog.resampling=false`
to use independent proposals throughout. The same fallback applies when the history
would exceed the device's storage-buffer range.

### Captured glass materials

The native material packer recognizes vanilla clear, tinted and stained glass sprites.
For resource packs, a material entry in the exported materials JSON can set
`"volume_glass": {"ior": 1.5, "transmittance_rgb_per_block": [0.98, 0.91, 0.84]}`.
The RGB values describe linear bulk transmission over one block inside the glass.
The default clear-glass IOR is 1.5. Stained-glass transmission is estimated from
the captured sprite unless an optical profile is supplied.

New MTL1 packs carry these optics in descriptor word 7. For an existing scene,
run the material packer with its original material JSON and sprite captures, adding
`--fog-optics-for /path/to/scene/materials.mtl --output /path/to/scene/fog-optics.bin`.
This makes a small sidecar bound to the original MTL1 digest and preserves existing
ray-layout fingerprints. A legacy MTL1 alone carries no glass identity. In legacy fog queries,
untagged translucent faces block the connection. Media-aware paths follow
the camera's surface and cutout rules.

The legacy estimator covers single scattering with a direct path or one
air/glass/air transmission pair. The unified and wavefront profiles add a
single planar reflection and two non-overlapping panes. Both pane faces
require outward winding. The [optical path walk](TRANSPORT.md#optical-volumes)
in profiles with `pathMedia` also tracks nested volumes and internal
reflections by continuation. Rough dielectric interfaces require separate surface shading.
