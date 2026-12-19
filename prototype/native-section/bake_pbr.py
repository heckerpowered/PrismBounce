"""Export a PrismBounce material library from the user's local 26.3 client."""
import argparse
from collections import Counter, defaultdict
import csv
import hashlib
import io
import json
from pathlib import Path
import struct
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

import numpy as np
from PIL import Image

from pbr.maps import bake_frame
from pbr.profiles import PROFILES
from pbr.vanilla import RULES, TRIMS, recipe_for


TEXTURES = "assets/minecraft/textures/"
MAPS = ("normal", "surface", "f0")
NON_SURFACE = {
    "gui": "interface", "font": "font", "mob_effect": "interface",
    "colormap": "tint lookup", "palettes": "palette lookup", "effect": "dithering",
    "misc": "screen, glint or shadow overlay",
}


def read_rgba(client, name):
    with client.open(TEXTURES + name + ".png") as stream, Image.open(stream) as image:
        return np.asarray(image.convert("RGBA"))


def frame_size(client, path, image):
    h, w = image.shape[:2]
    try:
        metadata = json.loads(client.read(TEXTURES + path + ".png.mcmeta"))
    except KeyError:
        return w, h
    animation = metadata.get("animation")
    if animation is None:
        return w, h
    if "width" not in animation and "height" not in animation:
        return min(w, h), min(w, h)
    return animation.get("width", w), animation.get("height", h)


def inventory(client):
    surfaces, skipped = {}, []
    for file in sorted(client.namelist()):
        if not file.startswith(TEXTURES) or not file.endswith(".png"):
            continue
        path = file[len(TEXTURES):-4]
        category = path.split("/")[0]
        if category in NON_SURFACE:
            skipped.append(("minecraft:" + path, NON_SURFACE[category]))
        elif category in RULES:
            surfaces[path] = recipe_for(path)
        else:
            raise ValueError(f"Unclassified texture directory {category}")
    return surfaces, skipped


def trim_variants(client, pixels):
    # The base image encodes palette indices by colour. A single template
    # can be inlaid with gold, amethyst, copper or any other trim material.
    sources = json.loads(client.read("assets/minecraft/atlases/items.json"))["sources"]
    source = next(s for s in sources if s["type"] == "minecraft:paletted_permutations")
    key = read_rgba(client, "palettes/" + source["palette_key"].split(":")[1]).reshape(-1, 4)
    for name, palette in source["permutations"].items():
        colors = read_rgba(client, "palettes/" + palette.split(":")[1]).reshape(-1, 4)
        variant = pixels.copy()
        for before, after in zip(key, colors, strict=True):
            if before[3] == 0:
                continue
            selected = np.all(pixels[:, :, :3] == before[:3], axis=2)
            variant[selected, :3] = after[:3]
            variant[selected, 3] = pixels[selected, 3].astype(np.uint16) * after[3] // 255
        yield name, TRIMS[name.removesuffix("_darker")], variant


def write_entry(archive, name, data):
    # No host timestamps or filesystem paths in the user's material archive.
    archive.writestr(ZipInfo(name), data, compress_type=ZIP_DEFLATED)


def sheet_averages(rgba, surface, f0):
    # The base material can be stone even when the sprite has metal inlays.
    # Summarize the finished channels across all tiles, independent of timing.
    coverage = rgba[:, :, 3].astype(np.float64)
    total = coverage.sum()
    if total == 0:
        return ("",) * 6
    channels = (*surface.transpose(2, 0, 1), *f0.transpose(2, 0, 1))
    return tuple(round(float((channel * coverage).sum() / (255 * total)), 6) for channel in channels)


def bake_sprite(archive, path, recipe, rgba, size):
    w, h = size
    height, width = rgba.shape[:2]
    if min(w, h) <= 0 or width % w or height % h:
        raise ValueError(f"{path}: frame dimensions do not divide sprite sheet")
    sheets = [np.empty((height, width, 3), dtype=np.uint8) for _ in MAPS]
    for y in range(0, height, h):
        for x in range(0, width, w):
            frame = rgba[y:y+h, x:x+w]
            tile = path.startswith("block/") and np.all(frame[:, :, 3] == 255)
            for sheet, values in zip(sheets, bake_frame(frame, recipe, tile), strict=True):
                sheet[y:y+h, x:x+w] = values
    for channel, sheet in zip(MAPS, sheets, strict=True):
        png = io.BytesIO()
        Image.fromarray(sheet).save(png, format="PNG")
        write_entry(archive, f"{channel}/{path}.png", png.getvalue())

    # MTL1 keeps the top-left frame even for animations with a custom timeline.
    # Completely transparent RGB may be discarded by the game's image decoder.
    first = rgba[:h, :w].copy()
    first[first[:, :, 3] == 0] = 0
    fingerprint = hashlib.sha256(struct.pack("<II", w, h) + first.tobytes()).hexdigest()
    profile = PROFILES[recipe.base]
    layers = " ".join(f"{selector}={name}" for selector, name in recipe.layers)
    normal, surface, f0 = sheets
    row = ("minecraft:" + path, w, h, fingerprint, recipe.base, profile.roughness,
           int(profile.conductor is not None), profile.ior if profile.conductor is None else "",
           profile.scatter_radius, profile.scatter_weight, layers, recipe.emission,
           (width // w) * (height // h), *sheet_averages(rgba, surface, f0))
    # Emission is keyed by sprite ID in PBE1. It does not participate in
    # resolving aliases in the anonymous MTL1 reflection table.
    key = hashlib.sha256(normal[:h, :w].tobytes() + surface[:h, :w, :2].tobytes()
                         + f0[:h, :w].tobytes()).digest()
    return row, (key, profile.roughness, profile.scatter_radius, profile.scatter_weight)


def catalog(rows):
    aliases = defaultdict(set)
    for row, material in rows:
        aliases[row[3]].add(material)
    text = io.StringIO()
    writer = csv.writer(text, delimiter="\t", lineterminator="\n")
    writer.writerow(("sprite", "frameWidth", "frameHeight", "frameSha256", "profile", "roughness",
                     "metallic", "ior", "scatterRadius", "scatterWeight", "layers", "emission", "binding",
                     "tiles", "meanRoughness", "metalFraction", "emissiveFraction", "meanF0R", "meanF0G", "meanF0B"))
    assigned = set()
    counts = Counter()
    for row, _ in sorted(rows):
        digest = row[3]
        if len(aliases[digest]) != 1:
            binding = "ambiguous"
        elif digest in assigned:
            binding = "alias"
        else:
            binding = "native"
            assigned.add(digest)
        counts[binding] += 1
        writer.writerow((*row[:12], binding, *row[12:]))
    print("Frame bindings:", dict(counts))
    return text.getvalue()


def profile_table():
    text = io.StringIO()
    writer = csv.writer(text, delimiter="\t", lineterminator="\n")
    writer.writerow(("profile", "roughness", "variation", "reliefTexels", "metallic", "ior",
                     "f0R", "f0G", "f0B", "scatterRadius", "scatterWeight"))
    for name, profile in sorted(PROFILES.items()):
        metallic = profile.conductor is not None
        writer.writerow((name, profile.roughness, profile.variation, profile.relief,
                         int(metallic), "" if metallic else profile.ior,
                         *(round(c, 8) for c in profile.f0), profile.scatter_radius, profile.scatter_weight))
    return text.getvalue()


def export(client, archive, surfaces, skipped):
    rows = []
    for path, recipe in surfaces.items():
        rgba = read_rgba(client, path)
        size = frame_size(client, path, rgba)
        rows.append(bake_sprite(archive, path, recipe, rgba, size))
        if path.startswith("trims/"):
            for suffix, variant, color in trim_variants(client, rgba):
                rows.append(bake_sprite(archive, path + "_" + suffix, variant, color, size))
    index = catalog(rows)
    write_entry(archive, "materials.tsv", index)
    write_entry(archive, "profiles.tsv", profile_table())
    write_entry(archive, "non-surfaces.tsv", "sprite\trole\n" + "".join(f"{p}\t{r}\n" for p, r in skipped))
    write_entry(archive, "README.md", Path(__file__).with_name("PBR.md").read_bytes())
    print("Minecraft 26.3:", dict(Counter(p.split("/")[0] for p in surfaces)))
    print(f"{len(PROFILES)} profiles, {len(surfaces)} textures + {len(rows)-len(surfaces)} trim variants, "
          f"{len(rows)*len(MAPS)} maps, {len(skipped)} non-surface inputs")
    return index


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("client", type=Path)
    parser.add_argument("output", type=Path, help="New materials.pbr.zip archive")
    parser.add_argument("--catalog", type=Path, help="Also write the standalone UTF-8 material table")
    args = parser.parse_args()
    with ZipFile(args.client) as client:
        if json.loads(client.read("version.json"))["id"] != "26.3":
            parser.error("Use a Minecraft Java 26.3 client JAR")
        surfaces, skipped = inventory(client)
        # Do not leave a partially authored archive after a missing recipe or PNG.
        data = io.BytesIO()
        with ZipFile(data, "w") as archive:
            index = export(client, archive, surfaces, skipped)
        with args.output.open("xb") as output:
            output.write(data.getbuffer())
        if args.catalog:
            with args.catalog.open("x", encoding="utf-8", newline="") as table:
                table.write(index)
