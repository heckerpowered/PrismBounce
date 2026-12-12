# Native textured Vulkan renderer (Fabric 26.3)

Build this alternate mod separately from the voxel prototype, not alongside it. The voxel
sources and build are not changed. The alternate JAR is inert without the native scene flag
and stock rendering then continues. Requires a Java 25 toolchain, the named 26.3 Fabric/Vulkan
runtime classpath and compatible patched mc-dlss/Streamline bindings as in the PrismBounce QA
fixture. The fork consumes these dependencies; it does not distribute them. To build, set
PRISM_CLASSPATH to the host classpath, including mc-dlss and its nested Streamline JAR,
and run bash build.sh. On Windows use the host separator (semicolon) in PRISM_CLASSPATH.

Place the following files in one scene directory. No sample private world or SDK is bundled:
- geometry.pbm: native-section PBM1 geometry
- materials.mtl: matching MTL1 sprite/material payload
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
capture. This QA-era sky uses fixed light orientation and cloud pattern with a configurable
sky gain; this does not hook dynamic sun, weather or a changing live world. The portable renderer keeps the separately tested Vulkan software BVH as a fallback.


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
candidates still apply the identical sampled alpha test; primary, secondary
and shadow/occlusion rays share traversal. The software path for older scenes
does not require supplemental data.

One BLAS is built per actual owner section and one TLAS for the static scene.
Camera motion and target-size changes keep these acceleration structures;
scene or Vulkan-device replacement retires them. Upload, initialization and
AS build are not part of the shader traversal speed. This adapter is
static; streaming/PTLAS, CLAS and opacity micromaps remain separate
experimental branches. It does not contain Minecraft captures, proprietary
SDK files or driver binaries.

## Scene path resampling

Choose a JVM option before launching the native renderer.

| Option | First camera sample per pixel |
| --- | --- |
| `-Dprism.restir=scene` (default) | Two fresh paths and up to two replays from the previous dispatch of this renderer |
| `-Dprism.restir=independent` | One independent path with the same lighting model as `scene` |
| `-Dprism.restir=fog` | Earlier lighting model with local fog resampling only |

Setting only the old `prism.fog.resampling` property selects `fog` for compatibility.
An explicit `prism.restir` takes precedence. Check the `PRISM_RESTIR` line for
the effective mode, history tile width and bytes per renderer.

Scene and independent sampling include diffuse direct sunlight, PBE1 area lights,
diffuse bounces, sky and clouds on escape, and single scattering along each of up
to three segments. Fog samples the upper sky hemisphere. Direct sunlight and
local lighting can connect to a surface or fog point through one smooth glass
pair. A diffuse hit on an emitter through such glass is excluded from the straight
path estimate. Camera and ordinary diffuse continuation rays still use the
capture's opaque/cutout policy. The sky model and static scene limits above apply.

The experiment uses random replay. All candidates share the current camera jitter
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

Each async renderer keeps its own camera and two history banks. Together they
need 32 bytes per tile plus 128 bytes for camera data. Tiles are 1×1 by default.
If the buffer would exceed `maxStorageBufferRange`, the renderer tries 2×2
tiles and then independent sampling.

## Fog lighting through windows

The native path samples direct sunlight and PBE1 emitting texels along camera and
bounce segments. Sun and sky strength follow the scene's `skyScale`. Local lights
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
ray-layout fingerprints. A legacy MTL1 alone carries no glass identity. Untagged
translucent faces block the fog-light connection, and cutouts use captured alpha.

This estimator covers single scattering with a direct path or one air/glass/air
transmission pair. It requires both pane faces with outward winding. Nested glass,
rough interfaces and internal-reflection chains need additional path families.
Camera surface shading uses its existing material policy.
