PrismBounce 0.1 · Iris shader pack for Minecraft Java Edition

Installation

1. Place the intact ZIP in the shaderpacks folder of your current instance.
2. Launch Minecraft Java Edition with Iris installed. Go to Options → Video
   Settings → Shader Packs and select PrismBounce-Iris.zip.
3. If your game version offers a Graphics API setting, choose OpenGL and
   restart when prompted.

In Shader Pack Settings, choose Low, Balanced, or High. You can also adjust
Indirect Lighting Strength, Ray Distance, Ray March Steps, Spatial Reuse
Neighbors, and Temporal Reuse Limit individually. Set Indirect Lighting
Strength to 0 to see the base image.

To see color bleeding, find a corner with a white floor, colored walls, and
glowstone. Enable Show Indirect Lighting.

How it works

Opaque terrain writes normals, material data, depth, and preset emission
strengths. Each half-resolution sample casts one cosine-weighted diffuse ray
and uses the current frame's depth to find a hit.

For temporal reuse, the shader reprojects the previous frame's reservoirs
using the camera transform and checks depth and normals. For spatial reuse,
it reevaluates neighboring hits and weights in the current frame and checks
the chosen path for screen-space occlusion. The denoiser uses previous-frame
lighting that passes the geometry checks. Depth and normals also limit color
bleeding across edges during upsampling.

Coverage and limitations

This prototype traces one diffuse bounce in screen space. Minecraft's
lightmap supplies the base lighting. The file shaders/block.properties lists
emissive blocks. Entities, water, and glass do not contribute to the bounce.

Off-screen and hidden geometry is unavailable to the tracer. Camera motion,
thin blocks, and screen edges can cause noise, missing bounce light, or light
leaks. This version omits custom sun shadows, specular tracing, and multiple
bounces.

Vulkan

This pack uses the official Iris OpenGL path. Vulkan hardware tracing requires
the renderer to build and bind BLAS and TLAS from chunk and instance geometry
and expose ray queries or a ray tracing pipeline to shaders. That interface
would let the tracer intersect the full scene and support future work on
multiple bounces and path reuse.
