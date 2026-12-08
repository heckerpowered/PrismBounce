# PrismBounce RR guide prototype
Uninstalled experiment. Not an RR integration or a verified render.
* Half-resolution colortex10 records the spatially resampled indirect estimate before temporal
  radiance accumulation. The upstream ReSTIR reservoir remains live; this is not a fresh independent path per pixel.
* Full-resolution colortex11-14 stage candidate linear HDR, diffuse albedo, zero specular
  (opaque diffuse terrain only), and world normal plus roughness 1. Diffuse alpha is a diagnostic
  marker, not a DLSS history-bias input. Nonterrain guides are placeholders.
* The normal display composition is unchanged in its own pass. Its GPU parity, shader loader
  format/phase admission, true HDR direct input, transparency, fully correct coverage, guide format,
  Vulkan synchronization and Vitrail-to-Streamline lifetime are not validated.
* Never enable Ray Reconstruction from this prototype alone. First capture target side after the
  Vitrail pass, check exact formats/extent/ownership and layouts, and validate source pixels.
