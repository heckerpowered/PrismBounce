"""Offline source data for PrismBounce's emitted radiance, not propagated block light."""
from dataclasses import dataclass
from math import isfinite
from pathlib import Path
import struct
from PIL import Image

def srgb_to_linear(x):
    return x / 12.92 if x <= .04045 else ((x + .055) / 1.055) ** 2.4

@dataclass(frozen=True)
class EmissionMap:
    width: int
    height: int
    # Row-major, v=0 at the top, linear RGB radiance already multiplied by mask.
    radiance: tuple

    def rgba32f(self):
        return b''.join(struct.pack('<4f', *rgb, 0.) for rgb in self.radiance)

    @property
    def texel_weights(self):
        return tuple(.2126*r+.7152*g+.0722*b for r,g,b in self.radiance)

    @property
    def average_luminance(self):
        return sum(self.texel_weights)/(self.width*self.height)

def source(*, block_level: int, texture: Path | None, authored_scale: float = 1.,
           fallback_tint=(1., .70, .38), fallback_scale=1., state_enabled=True):
    """Absent mask uses configured legacy radiance; explicit black never falls back."""
    if type(block_level) is not int or not 0 <= block_level <= 15:
        raise ValueError('block-state emission is an integer in [0, 15]')
    if not all(isfinite(x) and x >= 0 for x in (authored_scale, fallback_scale, *fallback_tint)):
        raise ValueError('emission parameters must be finite and nonnegative')
    if len(fallback_tint) != 3 or type(state_enabled) is not bool:
        raise ValueError('invalid fallback RGB or state gate')
    if texture is None:
        intensity = (block_level/15)*fallback_scale if state_enabled else 0.
        return EmissionMap(1, 1, (tuple(intensity*x for x in fallback_tint),))
    with Image.open(texture) as src:
        if src.format != 'PNG':
            raise ValueError('authored emission source must be PNG')
        rgba = src.convert('RGBA')
        scale = authored_scale if state_enabled else 0.
        rgb = tuple(tuple(srgb_to_linear(c/255) * (a/255)*scale for c in (r,g,b)) for r,g,b,a in rgba.getdata())
        return EmissionMap(rgba.width,rgba.height,rgb)
