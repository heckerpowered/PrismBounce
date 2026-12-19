# PrismBounce

PrismBounce is an experimental path tracer for Minecraft Java Edition. The goal is to use a single light transport model for world geometry, light sources, and participating media, with rasterization reserved for the 2D interface.

## Renderers

- [Native Vulkan renderer](prototype/vulkan-native/README.md) — An opt-in renderer for native chunk meshes and textured area lights. It builds separately, loads an external scene, and leaves the voxel renderer's defaults unchanged. The full build offers [three compute bloom modes](prototype/vulkan-native/BLOOM.md). Bloom is off by default.
- [Voxel renderer](prototype/vulkan/) — An isolated Fabric prototype for Minecraft Java 26.3. It combines voxel path tracing, scattering through the vanilla cloud texture, a DLSS Ray Reconstruction (RR) interface, and a standalone compute denoiser. It requires Vulkan, matching Fabric and Minecraft versions, LWJGL, Fabric Language Kotlin, mc-dlss, and NVIDIA runtimes. The repository includes neither third-party runtimes nor a standalone Gradle project.
- [Shader packs](shaderpacks/) — Earlier Iris, world-space lighting, and RR guide experiments. The current path tracer runs separately from these packs.

## Supporting prototypes

- [Distant terrain on CUDA](prototype/far-terrain-cuda/README.md) samples the density field of a 26.3 Overworld seed at a spacing determined by screen projection and exports the exposed faces.
- [Vanilla PBR material library](prototype/native-section/PBR.md) generates normal, roughness, metallic, F0, and emission maps from a local Java 26.3 client. The native path tracer can load the library for existing static scenes.
- The [native area light prototype](prototype/native-emission/README.md) samples textured emitters on native chunk meshes. Tests in an isolated Vulkan scene verified off-screen lanterns and occlusion. See the [Vulkan integration](prototype/native-emission/vulkan/README.md) for resource bindings and path shading. The original voxel test entry point remains in place.
- [Emission](prototype/emissive/README.md) provides a CPU reference for emissive textures and block-state emission.
- [Late warp](prototype/late-warp/README.md) contains a reference implementation and tests for rotational reprojection. Integration with in-game presentation is still pending.

## Project status

The production goal is to use RR when available and fall back to the project's own denoiser. Automatic fallback, frame generation, full material coverage, and live scenes still need verification. Assess real-time rendering with captured images and GPU data from the same frames. Configuration flags alone cannot establish what ran.

See [Rendering techniques and sources](TECHNIQUES.md) for implementation status, experiments, planned work, and links to the original papers and documentation.

## Quick checks

Run the Python `test_*.py` files from their respective directories. The emission tests require Pillow. Use `glslc` to compile the `*.comp` shaders in `prototype/vulkan/resources/`.

## License

PrismBounce's own code is available under the [MIT License](LICENSE). See [Third-party notices](THIRD_PARTY_NOTICES.md) for external code, runtimes, and assets.
