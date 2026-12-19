"""Emit dense indexed outer terrain pages, clipping out independently compiled vanilla chunks."""
import argparse
import json
from pathlib import Path
import struct
import zlib

import numpy as np

from adaptive_surface import AdaptiveSurface, COLUMN
from bake_outer import biome_surfaces, packed_origin, RANGE, SPRITES, VERTEX, VIEW_BYTES


def clip_edge(points, axis, limit, sign):
    clipped = []
    if not points:
        return clipped
    previous = points[-1]
    previous_inside = sign * (previous[axis] - limit) >= 0
    for point in points:
        inside = sign * (point[axis] - limit) >= 0
        if inside != previous_inside:
            t = (limit - previous[axis]) / (point[axis] - previous[axis])
            crossing = previous + t * (point - previous)
            crossing[axis] = limit
            clipped.append(crossing)
        if inside:
            clipped.append(point)
        previous, previous_inside = point, inside
    return clipped


def clip_native_footprints(vertices, triangles, origin, eye, native_radius, patches):
    positions = vertices['pos'].astype('f8') + origin
    world_uv = np.concatenate((positions, vertices['uv'].astype('f8')), axis=1)
    low = np.floor(positions[:, [0, 2]].min(axis=0) / 16).astype(int)
    high = np.floor(positions[:, [0, 2]].max(axis=0) / 16).astype(int)
    faces, colours = [], []
    for cx in range(low[0], high[0] + 1):
        for cz in range(low[1], high[1] + 1):
            if (cx * 16 + 8 - eye[0])**2 + (cz * 16 + 8 - eye[2])**2 <= native_radius**2 or (cx // 16, cz // 16) in patches:
                continue
            boundaries = [(0, cx * 16, 1), (0, cx * 16 + 16, -1), (2, cz * 16, 1), (2, cz * 16 + 16, -1)]
            for indices in triangles:
                polygon = list(world_uv[indices])
                for axis, limit, sign in boundaries:
                    polygon = clip_edge(polygon, axis, limit, sign)
                for i in range(1, len(polygon) - 1):
                    face = np.stack((polygon[0], polygon[i], polygon[i + 1]))
                    a = face[1, [0, 2]] - face[0, [0, 2]]
                    b = face[2, [0, 2]] - face[0, [0, 2]]
                    if abs(a[0] * b[1] - a[1] * b[0]) >= 1e-9:
                        faces.append(face)
                        colours.append(vertices['colour'][indices[0]])
    if not faces:
        return np.empty(0, VERTEX)
    raw = np.asarray(faces)
    result = np.empty(raw.shape[:2], VERTEX)
    result['pos'], result['uv'] = raw[:, :, :3] - origin, raw[:, :, 3:]
    result['colour'], result['light'] = np.asarray(colours)[:, None], 0x00f00000
    return result.ravel()


def encode_cells(model, rows, cols, steps, origin, atlas):
    positions, materials, colours = model.cells(rows, cols, steps)
    quads = np.stack((positions[:, :-1, :-1], positions[:, :-1, 1:], positions[:, 1:, 1:], positions[:, 1:, :-1]), axis=-2).reshape(-1, 4, 3)
    vertices = np.empty(quads.shape[:2], VERTEX)
    vertices['pos'] = quads - origin
    vertices['colour'], vertices['light'] = colours.reshape(-1, 1), 0x00f00000
    uv = atlas[materials.ravel()]
    for corner in range(4):
        vertices['uv'][:, corner, 0] = uv[:, 0] + (uv[:, 2] - uv[:, 0]) * (.97 if corner in (1, 2) else .03)
        vertices['uv'][:, corner, 1] = uv[:, 1] + (uv[:, 3] - uv[:, 1]) * (.97 if corner in (2, 3) else .03)
    triangles = np.array([0, 1, 2, 2, 3, 0])
    if np.cross(quads[0, 1] - quads[0, 0], quads[0, 2] - quads[0, 0])[1] < 0:
        triangles = triangles[::-1]
    return quads, vertices, triangles.reshape(2, 3)


def tile(model, i, ni, j, nj, origin, atlas, native_radius, patches):
    parts, indices = [], []
    count = 0
    for steps in (1, 2, 4, 8):
        rows, cols = np.where(model.levels[i:ni, j:nj] == steps)
        rows += i
        cols += j
        batch = max(128, 16384 // (steps * steps))
        for start in range(0, len(rows), batch):
            rr, cc = rows[start:start + batch], cols[start:start + batch]
            quads, vertices, triangles = encode_cells(model, rr, cc, steps, origin, atlas)
            radius_rows = np.repeat(rr, steps * steps)
            inside = model.r[radius_rows + 1] < native_radius - 32
            outside = model.r[radius_rows] > native_radius + 32
            low, high = quads[:, :, [0, 2]].min(axis=1), quads[:, :, [0, 2]].max(axis=1)
            for tx, tz in patches:
                x, z = tx * 256, tz * 256
                outside &= ~((high[:, 0] > x) & (low[:, 0] < x + 256) & (high[:, 1] > z) & (low[:, 1] < z + 256))
                inside |= (low[:, 0] >= x) & (high[:, 0] <= x + 256) & (low[:, 1] >= z) & (high[:, 1] <= z + 256)
            regular = vertices[outside & ~inside]
            if len(regular):
                parts.append(regular.ravel())
                indices.append((count + np.arange(len(regular))[:, None] * 4 + triangles.reshape(1, 6)).ravel())
                count += 4 * len(regular)
            for quad in vertices[~outside & ~inside]:
                poly = clip_native_footprints(quad, triangles, origin, model.eye, native_radius, patches)
                if len(poly):
                    parts.append(poly)
                    indices.append(np.arange(count, count + len(poly)))
                    count += len(poly)
    if count:
        width = 2 if count <= 65536 else 4
        index = np.concatenate(indices).astype('<u' + str(width))
        return packed_origin(*origin), 0, index.size, width, np.concatenate(parts).tobytes(), index.tobytes()


def write_page(path, header, radius, rows):
    table, vertices, indices = bytearray(), bytearray(), bytearray()
    for key, layer, size, width, data, ix in rows:
        indices.extend(bytes(-len(indices) % 4))
        table.extend(RANGE.pack(key, layer, size, width, len(vertices), len(indices), len(data) // VERTEX.itemsize))
        vertices.extend(data)
        indices.extend(ix)
    with path.open('xb') as out:
        compressor = zlib.compressobj(4)
        for part in (header, struct.pack('>ii', radius, len(rows)), table, struct.pack('>I', len(vertices)), vertices, struct.pack('>I', len(indices)), indices):
            out.write(compressor.compress(part))
        out.write(compressor.flush())


def build(data, inner, output):
    with np.load(data / 'survey-refined.npz', allow_pickle=False) as survey:
        view = json.loads((data / 'view.json').read_text())
        model = AdaptiveSurface(survey, np.load(data / 'levels.npy'), np.load(data / 'detail-keys.npy'), np.memmap(data / 'detail.bin', COLUMN, 'r'), view['eye'], biome_surfaces)
    atlas = np.array([view['atlas'][name] for name in SPRITES])
    patches = {(x, z) for x, z, *_ in json.loads((data / 'tiles.json').read_text())}
    raw = memoryview(zlib.decompress(inner.read_bytes()))
    if raw[:4] != b'PXV1' or raw[VIEW_BYTES:VIEW_BYTES + 5] != b'PXT1\0':
        raise ValueError('Expected a fixed-view indexed inner scene')
    header = bytes(raw[VIEW_BYTES:VIEW_BYTES + 7 + struct.unpack_from('>H', raw, VIEW_BYTES + 5)[0]])
    radius, native_radius = round(model.r[-1] / 16), 352 * 16
    pages, rows, size = [], [], 0
    output.mkdir(parents=True, exist_ok=True)
    def flush():
        path = output / f'adaptive-raw-{len(pages)}.pxm'
        write_page(path, header, radius, rows)
        pages.append(path.name)
    for i in range(0, len(model.r) - 1, 96):
        ni = min(i + 96, len(model.r) - 1)
        if model.r[ni] < native_radius - 32:
            continue
        for j in range(0, len(model.a) - 1, 128):
            nj = min(j + 128, len(model.a) - 1)
            r, a = model.r[(ni + i) // 2], model.a[(nj + j) // 2]
            ox = int(np.floor((model.eye[0] + r * np.sin(a)) / 16)) * 16
            oz = int(np.floor((model.eye[2] + r * np.cos(a)) / 16)) * 16
            row = tile(model, i, ni, j, nj, (ox, -80, oz), atlas, native_radius, patches)
            if row is None:
                continue
            if rows and size + len(row[4]) > 90000000:
                flush()
                rows, size = [], 0
            rows.append(row)
            size += len(row[4])
    if rows:
        flush()
    (output / 'adaptive-raw.json').write_text(json.dumps(pages))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('data', type=Path, help='Directory of sampled seed columns, camera atlas, and native tile coordinates')
    parser.add_argument('inner', type=Path, help='Base PXV1 archive supplying the renderer configuration header')
    parser.add_argument('output', type=Path, help='New directory for the dense reference pages')
    args = parser.parse_args()
    build(args.data, args.inner, args.output)
