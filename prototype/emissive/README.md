# PrismBounce emissive data prototype

The renderer consumes emitted linear RGB radiance, not Minecraft's propagated
block light. Record the raw vanilla block-state emission (Minecraft
BlockState.getLightEmission(), 0–15) separately if needed for fallback.
It is neither an energy unit nor a second contribution. If no authored mask
exists, the temporary calibrated fallback is state level/15 × fallback RGB
× fallback scale. Explicit authored maps replace that fallback even when black.

Input: explicit RGBA PNG selected by the material resolver. RGB is sRGB before
conversion; alpha is a linear intensity mask, not transparency. Linear RGB ×
alpha × authored strength is emitted radiance. Authors may assign a lit-state
gate to a material (e.g. an unlit furnace), but a decorative map on a level-0
block can emit. Nearest texel lookup suffices for the fixture; in the renderer
use the exact face/model UVs and appropriate filtering of premultiplied linear
radiance. Binary export is row-major little-endian RGBA32F, fourth lane reserved.
No block-light volume or bloom value is ingested.

Transport: add L_e at the first hit and bounce hits; to reliably light from
small or offscreen patches, build a scene-global emissive face/triangle list.
Area-sample it with weights world area × average emitted luminance, optionally
weighting texels within each light. Test shadow-ray visibility in shared scene.
Divide by the actual sampling PDF and use MIS with BSDF-hit emission so the
same light transport integral is not counted twice. Geometric normals determine
emitter facing unless explicitly two-sided. This MVP does not hook the actual
GPU shader; it proves source decoding plus direct transport with a CPU witness.
PNG layout is intentionally explicit, not an invented vanilla filename standard.

Run python -B test_emissive.py, then python -B offscreen_fixture.py.
