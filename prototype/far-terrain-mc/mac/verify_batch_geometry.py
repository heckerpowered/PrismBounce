"""Compare the fixed view's triangle order, geometry, attributes and transparent ranges."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import struct
import zlib

import numpy as np

from bake_outer import RANGE, VERTEX, VIEW_BYTES
from projected_faces import origin


def geometry(path):
    raw = memoryview(zlib.decompress(path.read_bytes()))
    if raw[:4] != b"PXV1" or raw[VIEW_BYTES:VIEW_BYTES + 5] != b"PXT1\0":
        raise ValueError(f"Expected a fixed-view triangle archive in {path}")
    header = VIEW_BYTES + 7 + struct.unpack_from(">H", raw, VIEW_BYTES + 5)[0]
    distance, count = struct.unpack_from(">ii", raw, header)
    end = header + 8 + count * RANGE.size
    vertex_start = end + 4
    index_start = vertex_start + struct.unpack_from(">I", raw, end)[0] + 4
    rows = list(RANGE.iter_unpack(raw[header + 8:end]))
    eye = np.array(struct.unpack_from(">3d", raw, 4))
    keys = list(dict.fromkeys(row[0] for row in rows))
    origins = {key: np.array(origin(key)) for key in keys}
    insertion_order = {key: index for index, key in enumerate(keys)}
    rows.sort(key=lambda row: (np.sum((origins[row[0]] + 8 - eye)**2), insertion_order[row[0]]))

    streams = [sha256() for _ in range(3)]
    liquid = sha256()
    totals = [0, 0, 0]
    draws = [0, 0, 0]
    canonical = np.dtype([("position", "<f8", 3), ("attributes", "V16")])
    for key, layer, size, width, vertex_offset, index_offset, vertex_count in rows:
        records = np.frombuffer(raw, VERTEX, vertex_count, vertex_start + vertex_offset)
        vertices = np.empty(vertex_count, canonical)
        vertices["position"] = records["pos"].astype("f8") + origins[key]
        attributes = records.view("u1").reshape(-1, VERTEX.itemsize)[:, 12:]
        vertices["attributes"] = attributes.copy().view("V16").ravel()
        if width:
            indices = np.frombuffer(raw, "<u" + str(width), size, index_start + index_offset)
        else:
            indices = (np.arange(size // 6)[:, None] * 4 + [0, 1, 2, 2, 3, 0]).ravel()
        streams[layer].update(vertices[indices].tobytes())
        draws[layer] += 1
        totals[layer] += size // 3
        if layer == 2:
            liquid.update(struct.pack(">qIII", key, size, width, vertex_count))
            liquid.update(records.tobytes())
            liquid.update(indices.tobytes())
    return dict(radius=distance, triangles=totals, ranges=draws, ordered_triangles=[s.hexdigest() for s in streams], transparent_ranges=liquid.hexdigest(), view=sha256(raw[:header]).hexdigest())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("original", type=Path)
    parser.add_argument("batched", type=Path)
    args = parser.parse_args()
    original, batched = geometry(args.original), geometry(args.batched)
    for key in ("radius", "triangles", "ordered_triangles", "transparent_ranges", "view"):
        if original[key] != batched[key]:
            raise SystemExit(f"Geometry mismatch in {key}")
    print(json.dumps(dict(original=original, batched=batched), indent=2))
