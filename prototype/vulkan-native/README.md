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
