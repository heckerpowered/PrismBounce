PrismBounce 0.2 · World-space voxel shaders for Minecraft Java 26.3

Installation

1. Install Fabric Loader, a Fabric API build for Minecraft 26.3, and Sodium.
2. Choose a shader loader. The reference setup uses Sodium 0.9.2 with either
   Vitrail 0.13.0-beta+mc26.3 for Vulkan or Iris 1.11.7+26.3 for OpenGL.
3. Place PrismBounce-26.3.zip in the shaderpacks folder of your current
   instance. Leave the ZIP intact.
4. In Video Settings, select the graphics API that matches your loader and
   restart the game. With Vitrail, press I to open the shader selector.
   With Iris, open Shader Packs from Video Settings.

How it works

Paths start on visible terrain surfaces produced by rasterization. Rays step
through an 80×64×80-block volume around the camera in world space. The presets
allow up to one, two, or three diffuse ray segments per path. Balanced uses two.
Opaque blocks outside the camera view can contribute bounced light, and voxel
occlusion checks block paths through solid geometry.

The shader reuses reservoirs across pixels and frames using an approach inspired
by ReSTIR GI. It then accumulates lighting over time and upsamples with depth
and normal weights. Enable Show Indirect Lighting to isolate the traced light.
The normal view also includes Minecraft's base lightmap.

Coverage and limitations

Voxels come from block meshes the loader submits to the shadow pass. Traced
lighting fades near the volume boundaries. Each occupied voxel approximates
a full block, with color taken from a representative block texture sample.

The tracing pass covers solid blocks and the full-block emitters listed in
block.properties. Water, glass, and entities use the base renderer. This model
cannot resolve exact intersections with small, transparent, or complex blocks.

Both graphics APIs use shader code to traverse the voxel grid cell by cell.
The Vulkan path uses ordinary shader operations. Camera motion may reveal noise,
brief ghosting, or changes at the edges. The High preset costs more to shade.

Shader loaders and algorithm

https://modrinth.com/project/oSIKhgz3/version/Q3nKuPKJ
https://modrinth.com/mod/iris/version/1.11.7%2B26.3-fabric
https://research.nvidia.com/publication/2021-06_restir-gi-path-resampling-real-time-path-tracing
