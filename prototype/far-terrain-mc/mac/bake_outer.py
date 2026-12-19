"""Bake a fixed-view far terrain archive from sampled vanilla heights and biomes."""

import argparse
import hashlib
import json
from pathlib import Path
import struct
import zlib

import numpy as np


VERTEX = np.dtype([("pos", "<f4", (3,)), ("colour", "<u4"), ("uv", "<f4", (2,)), ("light", "<u4")])
RANGE = struct.Struct(">qBiBiii")
VIEW_BYTES = 4 + struct.calcsize(">3d3f2i32f")
RADII = (640, 1280, 2560, 3200)
SPRITES = ("grass_block_top", "oak_leaves", "spruce_leaves", "stone", "sand", "snow", "water_still", "terracotta")


def biome_surfaces(names):
    heights = np.zeros(len(names))
    sprites = np.zeros(len(names), dtype=np.uint8)
    for i, name in enumerate(names):
        if any(part in name for part in ("forest", "taiga", "jungle", "grove", "swamp")):
            heights[i] = 12 if "old_growth" in name or "jungle" in name else 7
            sprites[i] = 2 if "taiga" in name or name == "grove" else 1
        elif "desert" in name or "beach" in name:
            sprites[i] = 4
        elif "badlands" in name:
            sprites[i] = 7
        elif any(part in name for part in ("snow", "frozen", "jagged", "ice_spikes")):
            sprites[i] = 5
        elif "stony" in name:
            sprites[i] = 3
    return heights, sprites


def sample_surface(survey, eye, stride):
    radii = survey["r"][::stride]
    angles = survey["az"][::stride]
    top = survey["top"][::stride, ::stride]
    biomes = survey["biome"][::stride, ::stride]
    grass = survey["grass"][::stride, ::stride].astype(np.uint32)
    canopy, land_sprites = biome_surfaces(survey["biome_names"])
    water = top < 63
    sprites = np.where(water, 6, land_sprites[biomes])
    y = np.where(water, 63., top + 1. + canopy[biomes])
    x = eye[0] + radii[:, None] * np.sin(angles)
    z = eye[2] + radii[:, None] * np.cos(angles)
    rgb = np.full(sprites.shape, 0xffffff, dtype=np.uint32)
    rgb[sprites == 0] = grass[sprites == 0]
    for sprite, tint in ((1, 0x65a14e), (2, 0x619961), (6, 0x3f76e4)):
        rgb[sprites == sprite] = tint
    colours = 0xff000000 | ((rgb & 255) << 16) | (rgb & 0xff00) | (rgb >> 16)
    return radii, angles, np.stack((x, y, z), axis=-1), sprites, colours


def visible_cells(view, radii, angles, y, dense):
    # Along one angular interval a complete nearer strip covers slopes up to
    # the lower of its two end points. Allow for interpolation and rasterization.
    slopes = (y - view["eye"][1]) / radii[:, None]
    edge_min = np.minimum(slopes[:, 1:], slopes[:, :-1])
    edge_max = np.maximum(slopes[:, 1:], slopes[:, :-1])
    prefix = np.maximum.accumulate(edge_min, axis=0)
    previous = np.vstack((np.full_like(prefix[:1], -np.inf), prefix[:-2]))
    if dense:
        horizon = previous - .0003
    else:
        centers = (angles[1:] + angles[:-1]) * .5
        inner = np.interp(centers, view["near_angles"], view["near_slope_floor"]) - .0045
        horizon = np.maximum(previous - .00006, inner)
    return np.maximum(edge_max[:-1], edge_max[1:]) >= horizon


def packed_origin(x, y, z):
    key = ((x & 67108863) << 38) | ((z & 67108863) << 12) | (y & 4095)
    return key - (1 << 64) if x < 0 else key


def mesh_tile(positions, sprites, colours, atlas, rows, columns, origin):
    count = len(rows)
    vertices = np.empty((count, 4), VERTEX)
    rect = atlas[sprites[rows, columns]]
    corners = [(rows, columns), (rows, columns + 1), (rows + 1, columns + 1), (rows + 1, columns)]
    order = np.array([0, 1, 2, 2, 3, 0])
    p0, p1, p2 = [positions[i[0], j[0]] for i, j in corners[:3]]
    if np.cross(p1 - p0, p2 - p0)[1] < 0:
        order = order[::-1]
    for k, (i, j) in enumerate(corners):
        vertices["pos"][:, k] = positions[i, j] - origin
        vertices["light"][:, k] = 0x00f00000
        vertices["colour"][:, k] = colours[rows, columns]
        vertices["uv"][:, k, 0] = rect[:, 0] + (rect[:, 2] - rect[:, 0]) * (.97 if k in (1, 2) else .03)
        vertices["uv"][:, k, 1] = rect[:, 1] + (rect[:, 3] - rect[:, 1]) * (.97 if k in (2, 3) else .03)
    if count * 4 > 65536:
        raise ValueError("Tile exceeds the 16-bit index range")
    indices = (np.arange(count)[:, None] * 4 + order).astype("<u2")
    return packed_origin(*origin), 0, count * 6, 2, vertices.tobytes(), indices.tobytes()


def terrain_tiles(survey, view, radius, dense):
    stride = 1 if dense else 2
    radii, angles, positions, sprites, colours = sample_surface(survey, view["eye"], stride)
    keep = visible_cells(view, radii, angles, positions[:, :, 1], dense)
    atlas = np.array([view["atlas"][name] for name in SPRITES])
    radial_step, angular_step = 32 // stride, 96 // stride
    last = np.searchsorted(radii, radius * 16)
    if last == len(radii) or radii[last] != radius * 16:
        raise ValueError("Selected radius is missing from the survey grid")
    for i in range(0, last, radial_step):
        end_i = min(i + radial_step, last)
        for j in range(0, len(angles) - 1, angular_step):
            end_j = min(j + angular_step, len(angles) - 1)
            rows, columns = np.where(keep[i:end_i, j:end_j])
            if not len(rows):
                continue
            center = positions[(i + end_i) // 2, (j + end_j) // 2]
            x, z = np.floor(center[[0, 2]] / 16).astype(int) * 16
            yield mesh_tile(positions, sprites, colours, atlas, rows + i, columns + j, (int(x), 64, int(z)))


def extend(source, output, radius, tiles):
    raw = memoryview(zlib.decompress(source))
    if raw[:4] != b"PXV1" or raw[VIEW_BYTES:VIEW_BYTES + 5] != b"PXT1\0":
        raise ValueError("Expected a fixed-view triangle archive")
    view_header = bytearray(raw[:VIEW_BYTES])
    far, near = np.float32(64 * radius), np.float32(.05)
    for i, value in [(10, (far + near) / (far - near)), (14, 2 * far * near / (far - near))]:
        struct.pack_into(">f", view_header, VIEW_BYTES - 64 + i * 4, float(value))

    base = VIEW_BYTES + 7 + struct.unpack_from(">H", raw, VIEW_BYTES + 5)[0]
    distance, count = struct.unpack_from(">ii", raw, base)
    if distance != 320:
        raise ValueError("Expected the measured 320-chunk inner view")
    start = base + 8
    end = start + count * RANGE.size
    table = bytearray(raw[start:end])
    vertex_size = struct.unpack_from(">I", raw, end)[0]
    vertices = bytearray(raw[end + 4:end + 4 + vertex_size])
    indices = bytearray(raw[end + 8 + vertex_size:])
    for key, layer, size, width, data, ix in tiles:
        indices.extend(bytes((-len(indices)) % 4))
        table.extend(RANGE.pack(key, layer, size, width, len(vertices), len(indices), len(data) // VERTEX.itemsize))
        vertices.extend(data)
        indices.extend(ix)
        count += 1
    parts = [view_header, raw[VIEW_BYTES:base], struct.pack(">ii", radius, count), table, struct.pack(">I", len(vertices)), vertices, struct.pack(">I", len(indices)), indices]
    with output.open("xb") as dest:
        compressor = zlib.compressobj(4)
        for part in parts:
            dest.write(compressor.compress(part))
        dest.write(compressor.flush())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", type=Path, help="Packaged 320-chunk fixed-camera scene")
    parser.add_argument("output", type=Path, help="New PXV1 scene file")
    parser.add_argument("--radius", type=int, choices=RADII, default=3200)
    parser.add_argument("--dense", action="store_true", help="Use the finer comparison surface")
    parser.add_argument("--data", type=Path, default=Path(__file__).resolve().parent)
    args = parser.parse_args()
    view = json.loads((args.data / "view.json").read_text())
    source = args.base.read_bytes()
    if hashlib.sha256(source).hexdigest() != view["base_sha256"]:
        parser.error("Input archive does not match the reference view")
    with np.load(args.data / "survey.npz", allow_pickle=False) as survey:
        extend(source, args.output, args.radius, terrain_tiles(survey, view, args.radius, args.dense))


if __name__ == "__main__":
    main()
