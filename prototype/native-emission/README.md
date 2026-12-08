# Native surface emission NEE
PBE1 is a supplemental read-only uint SSBO (one extra binding); PBM1 retains
positions and sprite-local UVs; MTL1 retains albedo/alpha and state/quad
emission. PBE1 packs a scene-global CDF weighted by triangle area and
per-material average texture luminance. The sampled position is on the
actual triangle, its UV selects linear radiance and native sprite alpha gates
coverage. There is no synthetic point emitter. Some lantern frame triangles
may be sampled with zero radiance; rejecting them without resampling is
unbiased (weights are proposal only) at lower efficiency.

GLSL needs PRISM_EMITTER_WORD, PRISM_MESH_WORD, native mesh helpers and a
prismEmitterOccluded callback into the live scene. Call prismEstimateDiffuseDirect
at each non-delta Lambertian hit with three independent uniform [0,1) values.
At camera/delta hit add front-face Le unweighted. At a non-delta BSDF-hit add
front-face Le weighted by prismEmitterPowerWeight(prevBsdfPdf, prismEmitterHitPdf
(packedTriangleIndex, distanceSquared, cosLight)). Use raw geometric normal
before face-forward for front-face/cosLight. Save position and sampled PDF of
the previous hit; preserve throughput and apply identical wavelength/color.
Generator black authored maps suppress fallback. Explicit map RGB is sRGB and
alpha is linear emission mask; alpha of the native underlying cutout serves
as coverage. Vanilla fallback currently covers recognizable lantern/torch
pixels only, with an intentionally provisional calibrated scale. No
vanilla light-propagation data or baked quad brightness is added.
Existing mesh PrismMeshHit needs uint packed triangle ID, or use root's
newer equivalent. Thin translucent alpha is approximate; do not equate
it with actual light attenuation in shadows.
