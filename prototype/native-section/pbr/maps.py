"""Bake numerical material channels from a single un-tinted RGBA8 sprite frame."""
import numpy as np

from .profiles import PROFILES


def mask(name, rgb):
    # Classify in the authored 8-bit palette, before biome tint or sRGB decode.
    r, g, b = rgb.transpose(2, 0, 1)
    high, low = rgb.max(axis=2), rgb.min(axis=2)
    chroma = high - low
    match name:
        case "all": return np.ones_like(r, dtype=bool)
        case "neutral": return chroma <= 14
        case "ore": return chroma > 12
        case "coal": return ((high < 78) & (chroma <= 3)) | ((g > b + 5) & (g < 80))
        case "dark": return high < 83
        case "bright": return high >= 185
        case "pale": return (low > 110) & (chroma < 52)
        case "red": return (r > g + 26) & (r > b + 36) & (g < b + 18)
        case "green": return (g > r + 4) & (g > b + 10)
        case "blue": return (b > r + 18) & (b > g + 10)
        case "cyan": return (g > r + 45) & (b > r + 55) & (high > 125)
        case "purple": return (b > r + 35) & (b > g + 70) & (b >= 112)
        case "path": return (g > b + 42) & (r < g + 38)
        case "litter": return (b <= 36) & (g > b + 12)
        case "mycelium": return (g <= b + 8) & (chroma > 0)
        case "crimson": return r > g + 74
        case "wood": return (r > g + 12) & (g > b + 10)
        case "shelf": return (r > g) & (r < g + 50) & (g > b) & (g <= b + 62)
        # Wood and shadowed gold overlap in hue. Select the shared handle
        # palette, including its outline, instead of thresholding saturation.
        case "handle":
            return np.isin((r.astype(np.int32) << 16) | (g.astype(np.int32) << 8) | b,
                           (0x281E0B, 0x493615, 0x684E1E, 0x896727, 0x67290B, 0x411805, 0xA34B22, 0xBA5F34))
        case "netherite_grip": return (r > g + 28) & (g >= b)
        case "bucket_fill": return chroma > 0
        case "sulfur_core": return r > g + 15
        case "bucket_water": return ((b > g + 80) & (g > r)) | ((g > r + 60) & (g > b))
        case "quartz": return (g > 74) & (b > 51)
        case "gold": return (r > g + 26) & (g > b + 15)
        case "rail_gold": return (r > 185) & (g > 110) & (b < 70)
        case "nether_gold": return (r > 155) & (g > b + 33)
        case "copper": return (r > g + 28) & (r > b + 40)
        case "patina": return g > r + 5
        case "tarnish": return r + 10 >= g
        case "flame": return (r >= 185) & (((r >= g) & (g > b + 14)) | (low >= 214))
        case "soul": return ((b >= 145) & (g > r + 38)) | (low >= 225)
        case "green_fire": return ((g > r + 48) & (abs(b - r) < 14)) | (low >= 205)
        case "ember": return (r >= 186) & (r > g) & (g > b + 30)
        case "red_light": return (r > 165) & (r > g + 32)
        case "amber": return (r >= 195) & (g >= 122)
        case "honey": return ((r >= 200) & (g > b + 90)) | (low > 204)
        case "bottled_honey": return (r > g + 35) & (g > b + 65)
        case "brown_glass": return (r > 86) & (g > 45)
        case "pearl": return (g >= 175) & (r >= 145)
        case "pumpkin_light": return (r >= 250) & (g >= 185)
        case "berries": return (r > 150) & (r > g + 14)
        case "wick":
            rows = np.arange(len(r))[:, None] / len(r)
            return (rows >= 6 / 16) & (rows < 8 / 16)
        case "bulb": return (r > 175) & (g >= 110) & ((g > b + 37) | (low > 175))
        case "trial": return (r >= 185) | ((b > 155) & (g > 100))
        case _: raise ValueError(f"Unknown material mask {name}")


def normal_map(height, covered, tile):
    # A missing neighbour has the centre height. A transparent border should
    # never carve a trench around a leaf or connect two animation frames.
    h = np.pad(np.where(covered, height, np.nan), 1, mode="wrap" if tile else "edge")

    def delta(dx, dy):
        neighbor = h[1+dy:1+dy+height.shape[0], 1+dx:1+dx+height.shape[1]]
        return np.where(np.isnan(neighbor), 0., neighbor - height)

    x = 2 * (delta(-1, 0) - delta(1, 0))
    y = 2 * (delta(0, -1) - delta(0, 1))
    for dx in (-1, 1):
        for dy in (-1, 1):
            corner = delta(dx, dy)
            x -= dx * corner
            y -= dy * corner
    normal = np.stack((x, y, np.full_like(x, 8.)), axis=2)
    normal /= np.linalg.norm(normal, axis=2, keepdims=True)
    normal[~covered] = (0., 0., 1.)
    # Zero slope is exactly byte 128. +X and +Y point along increasing U and V.
    return np.rint(128 + normal * 127).astype(np.uint8)


def unorm8(values):
    return np.rint(255 * np.clip(values, 0., 1.)).astype(np.uint8)


def bake_frame(rgba, recipe, tile):
    rgb = rgba[:, :, :3].astype(np.int16)
    covered = rgba[:, :, 3] > 0
    luma = rgb @ np.array([.2126, .7152, .0722], dtype=np.float32)
    # Limit the contrast gain on near-uniform sprites. Biome tint, light level
    # and unrelated frames on the same sheet never affect the relief.
    lo, hi = np.percentile(luma[covered], (2, 98)) if covered.any() else (0., 0.)
    relief = np.clip((2*luma - hi - lo) / max(54., hi-lo), -1., 1.)
    height = np.zeros_like(luma)
    surface = np.zeros_like(rgb, dtype=np.float32)
    f0 = np.zeros_like(surface)
    for selector, name in (("all", recipe.base), *recipe.layers):
        profile = PROFILES[name]
        selected = covered & mask(selector, rgb)
        offset = relief[selected]
        height[selected] = .5 * profile.relief * offset
        surface[selected, 0] = profile.roughness - profile.variation * offset
        surface[selected, 1] = float(profile.conductor is not None)
        f0[selected] = profile.f0
        if profile.conductor is not None:
            f0[selected] *= (1. + .13 * offset[:, None])
    if recipe.emission:
        surface[:, :, 2] = covered & mask(recipe.emission, rgb)
    return normal_map(height, covered, tile), unorm8(surface), unorm8(f0)
