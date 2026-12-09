"""Pack native SpriteContents bytes for secondary rays, without decoding PNG."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import struct

def sprites(paths, shared_root=None):
    result, decoded_files = {}, {}
    shared_root = shared_root.resolve() if shared_root else None
    for capture in paths:
        directory = capture.parent.resolve()
        root = shared_root or directory
        if not capture.resolve().is_relative_to(root):
            raise ValueError("Capture file escaped declared capture root")
        for sprite in json.loads(capture.read_text(encoding="utf-8"))["sprites"]:
            name = (sprite["atlas"], sprite["id"])
            p = (directory / sprite["rgbaFile"]).resolve()
            if not p.is_relative_to(root):
                raise ValueError("Sprite file escaped capture")
            w, h, fw, fh = [int(sprite[k]) for k in ("width", "height", "frameWidth", "frameHeight")]
            key = (p,w,h,fw,fh)
            if key not in decoded_files:
                b = p.read_bytes()
                if not 0 < fw <= w or not 0 < fh <= h or len(b) != 4*w*h:
                    raise ValueError("Invalid sprite sheet")
                decoded_files[key] = b"".join(b[4*w*y:4*w*y+4*fw] for y in range(fh))
            frame = decoded_files[key]
            current = (fw, fh, frame)
            if name in result and result[name] != current:
                raise ValueError(f"Sprite differs between captures: {name}")
            result[name] = current
    return result

def glass_optics(material, rgba):
    """MTL1 reserved word: IOR in hundredths above 1 and linear RGB bulk T per block."""
    profile = material.get("volume_glass")
    if profile is not None:
        ior = profile["ior"]
        transmission = profile["transmittance_rgb_per_block"]
    else:
        sprite = material.get("sprite") or ""
        if not sprite.startswith("minecraft:block/"):
            return 0
        name = sprite.removeprefix("minecraft:block/").removesuffix("_pane_top")
        if name == "glass":
            transmission = (0.99,) * 3
        elif name.endswith("_stained_glass") or name == "tinted_glass":
            # Resource packs can supply an explicit measured profile in the material sidecar.
            weight = sum(rgba[3::4])
            if not weight:
                return 0
            def linear(c):
                s = c / 255
                return s / 12.92 if s <= 0.04045 else ((s + 0.055) / 1.055) ** 2.4
            transmission = [sum(linear(c) * a for c, a in zip(rgba[k::4], rgba[3::4])) / weight
                            for k in range(3)]
        else:
            return 0
        ior = 1.5
    if not 1.01 <= ior <= 3.55 or len(transmission) != 3 or not all(
            math.isfinite(c) and 0 <= c <= 1 for c in transmission):
        raise ValueError("Invalid glass IOR or one-block RGB transmittance")
    return (round((ior - 1) * 100) << 24) | sum(round(c * 255) << (8 * i) for i, c in enumerate(transmission))


def optical_sidecar(original, packed):
    """Bind optical words to an existing byte-identical capture, apart from those words."""
    if len(original) != len(packed):
        raise ValueError("Captured materials differ in size from the existing MTL1")
    count, = struct.unpack_from("<I", packed, 4)
    comparable = bytearray(packed)
    optics = bytearray()
    for i in range(count):
        at = 16 + 32 * i + 28
        optics.extend(packed[at:at+4])
        comparable[at:at+4] = original[at:at+4]
    if comparable != original:
        raise ValueError("Material IDs, descriptors or texels differ from the existing MTL1")
    return struct.pack("<4sI", b"FGO1", count) + hashlib.sha256(original).digest() + optics


def pack(materials, sources):
    records = []
    pixels = bytearray()
    sprite_offsets = {}
    for m in materials:
        name = (m["atlas"], m["sprite"])
        if name not in sources:
            raise ValueError(f"Uncaptured sprite {name}; provide the original atlas or explicitly omit this draw")
        w, h, rgba = sources[name]
        if name not in sprite_offsets:
            sprite_offsets[name] = len(pixels)//4
            pixels.extend(rgba)
        layer = m["layer"].upper()
        if "TRANSLUCENT" in layer:
            alpha_policy = 2
        else:
            alpha_policy = int("CUTOUT" in layer)
        records.append(struct.pack("<8I",w,h,sprite_offsets[name],alpha_policy,m["tint_argb"],m["state_emission"],m["quad_emission"],glass_optics(m, rgba)))
    first_pixel = 4 + 8*len(materials)
    return struct.pack("<4sIII",b"MTL1",len(materials),first_pixel,len(pixels)//4)+b"".join(records)+pixels

if __name__ == "__main__":
    a=argparse.ArgumentParser(description=__doc__)
    a.add_argument("--materials",type=Path,required=True)
    a.add_argument("--output",type=Path,required=True)
    a.add_argument("--sprite-root",type=Path,help="Shared capture root allowed to store deduplicated sprite files")
    a.add_argument("--fog-optics-for",type=Path,help="Write an optical sidecar for this existing materials.mtl")
    a.add_argument("captures",nargs="+",type=Path)
    c=a.parse_args()
    b=pack(json.loads(c.materials.read_text(encoding="utf-8")),sprites(c.captures,c.sprite_root))
    if c.fog_optics_for:
        b = optical_sidecar(c.fog_optics_for.read_bytes(), b)
    with c.output.open("xb") as f:
        f.write(b)
