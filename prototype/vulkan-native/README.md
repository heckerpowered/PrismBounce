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
sky gain; this does not hook dynamic sun, weather or a changing live world. It is a Vulkan
software BVH compute kernel, not hardware triangle traversal. Java and GLSL were compiled
against the Windows 26.3 fixture; the former fixed-camera ancestor was tested on RTX 5080.
The portable package still needs an in-game exercise of live camera/reset/resize behavior.
