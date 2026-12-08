"""Pack native SpriteContents bytes for secondary rays, without decoding PNG."""
import argparse
import json
from pathlib import Path
import struct

def sprites(paths):
    result = {}
    for capture in paths:
        root = capture.parent.resolve()
        for sprite in json.loads(capture.read_text(encoding="utf-8"))["sprites"]:
            name = (sprite["atlas"], sprite["id"])
            p = (root / sprite["rgbaFile"]).resolve()
            if not p.is_relative_to(root):
                raise ValueError("Sprite file escaped capture")
            w, h, fw, fh = [int(sprite[k]) for k in ("width", "height", "frameWidth", "frameHeight")]
            b = p.read_bytes()
            if not 0 < fw <= w or not 0 < fh <= h or len(b) != 4*w*h:
                raise ValueError("Invalid sprite sheet")
            frame = b"".join(b[4*w*y:4*w*y+4*fw] for y in range(fh))
            current = (fw, fh, frame)
            if name in result and result[name] != current:
                raise ValueError(f"Sprite differs between captures: {name}")
            result[name] = current
    return result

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
        records.append(struct.pack("<8I",w,h,sprite_offsets[name],alpha_policy,m["tint_argb"],m["state_emission"],m["quad_emission"],0))
    first_pixel = 4 + 8*len(materials)
    return struct.pack("<4sIII",b"MTL1",len(materials),first_pixel,len(pixels)//4)+b"".join(records)+pixels

if __name__ == "__main__":
    a=argparse.ArgumentParser(description=__doc__)
    a.add_argument("--materials",type=Path,required=True)
    a.add_argument("--output",type=Path,required=True)
    a.add_argument("captures",nargs="+",type=Path)
    c=a.parse_args()
    b=pack(json.loads(c.materials.read_text(encoding="utf-8")),sprites(c.captures))
    with c.output.open("xb") as f:
        f.write(b)
