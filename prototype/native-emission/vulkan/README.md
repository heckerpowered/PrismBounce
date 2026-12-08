# Vulkan emitter binding

Add the Java helper package to the Java adapter and use
`NativeEmissionSceneBuffer.pack(pbm1, mtl1, pbe1, cloudWords).words()` to
upload the existing terrain SSBO (binding 1). Size from `words.remaining()*4`;
copy via the existing coherent mapped memory (or staging upload), not via a
separate queue. Header is two u32 lengths, PBM1, MTL1, PBE1, caller-owned tail.
PBE1 version and cross-counts are validated before the device sees anything.

Shader include order: `native_emission_binding.glsl`, native PBM1 BVH,
`prism_emitters.glsl`, `emission_path.glsl`. The BVH hit record needs original
packed triangle ID, sprite UV and geometric normal before face-forward.
`prismEmitterOccluded` queries the alpha-tested native world BVH with the
supplied finite endpoint. A participating-media backend should also multiply
the accepted NEE contribution by segment visibility/transmittance; this
closure defaults to vacuum visibility. The BSDF segment already includes
medium attenuation through its normal path.

The renderer calls `prismEmissionHit` at every world hit and
`prismEmissionNee` when continuing with a non-delta sampled bounce; never
keep the previous vanilla baked/emission contribution alongside them.
RTX5080 proof used identical hooks on the native Vulkan scene shader.
Opaque/cutout path only; downstream transparent media is not implemented.
Test mode: feed an identical PBE1 structure packed with no radiance and
no proposal records (for vanilla fallback set strength 0 and omit
authored maps), or set all authored strengths to 0. The renderer continues to
consume the same RNG dimensions in every arm; no camera or world is overridden.

Only pure Java and GLSL sources. Example tests run as:
`javac -d tmp NativeEmissionSceneBuffer*.java` then
`java -cp tmp prism.nativeemission.NativeEmissionSceneBufferTest`.
