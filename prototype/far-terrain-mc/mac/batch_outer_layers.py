"""Combine consecutive, same-layer draws in an existing fixed-view 3,200-chunk scene."""
import argparse
from collections import Counter
from dataclasses import dataclass
from pathlib import Path
import struct
import zlib

import numpy as np

from assemble_verified_scene import ranges
from bake_outer import RANGE, VERTEX, VIEW_BYTES, extend
from projected_faces import origin


@dataclass
class Part:
    key: int
    layer: int
    count: int
    width: int
    vertices: memoryview
    indices: memoryview

    def row(self):
        return self.key, self.layer, self.count, self.width, self.vertices, self.indices


def inner_layout(raw):
    if raw[:4] != b"PXV1" or raw[VIEW_BYTES:VIEW_BYTES + 5] != b"PXT1\0":
        raise ValueError("Expected a fixed-view indexed inner mesh")
    offset = VIEW_BYTES + 7 + struct.unpack_from(">H", raw, VIEW_BYTES + 5)[0]
    distance, count = struct.unpack_from(">ii", raw, offset)
    if distance != 320:
        raise ValueError("Expected the original 320-chunk inner mesh")
    table = memoryview(raw)[offset + 8:offset + 8 + count * RANGE.size]
    return [(key, layer) for key, layer, *_ in RANGE.iter_unpack(table)]


def positions_at_origin(vertices, source, target, camera_block):
    delta = source - target
    world_relative = vertices.astype(np.float64) + delta
    moved = world_relative.astype(np.float32)
    if not np.array_equal(moved.astype(np.float64), world_relative):
        return None
    # Match terrain.vsh's rounded Position + (ChunkPosition - CameraBlockPos)
    # before the shared fractional camera offset is added.
    original_view = vertices + (source - camera_block).astype(np.float32)
    new_view = moved + (target - camera_block).astype(np.float32)
    if not np.array_equal(original_view.view(np.uint32), new_view.view(np.uint32)):
        return None
    return moved


def merge(run):
    if len(run) == 1:
        return run[0][0]
    key, layer = run[0][0].key, run[0][0].layer
    vertices, indices = [], []
    offset = 0
    for part, positions in run:
        records = np.frombuffer(part.vertices, VERTEX).copy()
        if positions is not None:
            records["pos"] = positions
        vertices.append(records)
        index = np.frombuffer(part.indices, "<u" + str(part.width)).astype(np.uint32)
        indices.append(index + offset)
        offset += len(records)
    width = 2 if offset <= 65536 else 4
    index = np.concatenate(indices).astype("<u" + str(width))
    return Part(key, layer, index.size, width, np.concatenate(vertices).tobytes(), index.tobytes())


def batch_rows(inner, parts, max_vertices):
    raw = zlib.decompress(inner)
    near = inner_layout(raw)
    eye = np.array(struct.unpack_from(">3d", raw, 4))
    camera_block = np.floor(eye).astype(np.int64)
    outer = {(p.key, p.layer): p for p in parts}
    layout = [*near, *outer]
    if len(outer) != len(parts) or len(set(layout)) != len(layout):
        raise ValueError("Duplicate section and layer")
    keys = dict.fromkeys(key for key, _ in layout)
    origins = {key: np.array(origin(key)) for key in keys}
    # Minecraft sorts by section center distance. The archive insertion order
    # breaks ties. Include unchanged inner draws as barriers in each layer.
    ordered = sorted(keys, key=lambda key: np.sum((origins[key] + 8 - eye)**2))
    present = set(layout)
    output = dict(outer)
    for layer in (0, 1):
        run = []
        size = 0

        def flush():
            nonlocal run, size
            if run:
                combined = merge(run)
                output[combined.key, layer] = combined
                for part, _ in run[1:]:
                    del output[part.key, layer]
                run = []
                size = 0

        for key in ordered:
            if (key, layer) not in present:
                continue
            part = outer.get((key, layer))
            if part is None:
                flush()
                continue
            count = len(part.vertices) // VERTEX.itemsize
            if size + count > max_vertices:
                flush()
            source = np.frombuffer(part.vertices, VERTEX)["pos"]
            moved = None
            if run:
                moved = positions_at_origin(source, origins[key], origins[run[0][0].key], camera_block)
                if moved is None:
                    flush()
            run.append((part, moved))
            size += count
        flush()
    # Retain the order of the section keys even if a section loses its first layer.
    return [output[key, layer].row() for key in keys for layer in (0, 1, 2) if (key, layer) in output]


def build(inner, parts, output, max_vertices=4096):
    source = inner.read_bytes()
    original = [Part(*row) for path in parts for row in ranges(path)]
    if any(p.layer not in (0, 1, 2) for p in original):
        raise ValueError("Unexpected terrain layer in 26.3 archive")
    grouped = batch_rows(source, original, max_vertices)
    extend(source, output, 3200, grouped)
    return dict(before=len(original), after=len(grouped), layer_ranges_before=dict(Counter(p.layer for p in original)), layer_ranges_after=dict(Counter(p[1] for p in grouped)))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("inner", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("parts", type=Path, nargs="+", help="Verified outer mesh parts in original archive order")
    args = parser.parse_args()
    print(build(args.inner, args.parts, args.output))
