"""Refine a fixed-view PXV1 using native translucent quad IDs at 17 sample positions.

A diagnostic draw writes its quad ID with unit alpha. Removing all previously
observed quads exposes other contributing layers. A completed state records an
empty pass. Certify the final archive again with the original materials.
"""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import zlib
from zipfile import ZipFile

import numpy as np

from projected_faces import SAMPLE_SUFFIXES, VERTEX, archive_digest, origin, write_archive
from transparent_coverage import filter_translucent

RANGE = struct.Struct('>qBiBiii')
VIEW = struct.Struct('>3d3f2i32f')
ID_BIT = 1 << 23


def load_view(path):
    raw = memoryview(zlib.decompress(path.read_bytes()))
    start = 4 + VIEW.size
    if len(raw) < start+15 or raw[:4] != b'PXV1' or raw[start:start+5] != b'PXT1\0':
        raise ValueError('Expected a fixed-view PXV1 triangle archive')
    view = VIEW.unpack_from(raw, 4)
    header_end = start + 7 + struct.unpack_from('>H', raw, start+5)[0]
    if header_end+8 > len(raw):
        raise ValueError('Invalid terrain header length')
    distance, count = struct.unpack_from('>ii', raw, header_end)
    table = header_end + 8
    end = table + count * RANGE.size
    if count <= 0 or end + 8 > len(raw):
        raise ValueError('Invalid range table length')
    vertices = end + 4
    indices = vertices + struct.unpack_from('>I', raw, end)[0] + 4
    if indices > len(raw) or indices + struct.unpack_from('>I', raw, indices-4)[0] != len(raw):
        raise ValueError('Invalid index buffer length')
    rows = []
    for key, layer, size, width, v, ix, vertex_count in RANGE.iter_unpack(raw[table:end]):
        valid_draw = layer in (0, 1, 2) and width in (0, 2, 4) and size > 0 and size % 3 == 0
        vertex_end = v + vertex_count*VERTEX.itemsize
        index_end = indices + ix + size*width
        if not valid_draw or vertex_count <= 0 or v < 0 or ix < 0 or vertex_end > indices-vertices-4 or index_end > len(raw):
            raise ValueError('Invalid terrain range')
        if layer == 2 and (size % 6 or vertex_count != size//6*4):
            raise ValueError('Expected a four-vertex native translucent quad')
        rows.append((key, layer, size, width, np.frombuffer(raw, VERTEX, vertex_count, vertices+v), raw[indices+ix:indices+ix+size*width]))
    return raw[:start], raw[start:header_end], distance, view, rows


def state(path, source, minimum, count):
    if path is None:
        return np.zeros(count+1, dtype=bool), False
    with np.load(path, allow_pickle=False) as data:
        bits = data['hits']
        if str(data['source']) != source or float(data['minimum']) != minimum or int(data['count']) != count or bits.dtype != np.uint8 or bits.shape != ((count+8)//8,):
            raise ValueError('Feedback belongs to a different source or distance band')
        return np.unpackbits(bits, count=count+1).astype(bool), bool(data['complete'])


def in_band(key, view, minimum):
    x, _, z = origin(key)
    return (x+8-view[0])**2 + (z+8-view[2])**2 >= minimum**2


def mesh_parts(loaded, hit, minimum, probe):
    _, header, distance, view, rows = loaded
    table, vertices, indices = bytearray(), bytearray(), bytearray()
    next_id = 1
    for key, layer, size, width, data, ix in rows:
        if layer == 2 and in_band(key, view, minimum):
            quads = data.reshape(-1, 4)
            ids = np.arange(next_id, next_id+len(quads))
            next_id += len(quads)
            keep = ~hit[ids] if probe else hit[ids]
            if not keep.any():
                continue
            quads, ix, width = filter_translucent(quads, ix, width, keep)
            if probe:
                quads = quads.copy()
                rgba = quads['colour']
                rgba[:] = (rgba & 0xff000000) | (ID_BIT | ids[keep].astype('<u4'))[:, None]
            data = quads.reshape(-1)
            size = len(quads)*6
        elif probe:
            data = data.copy()
            data['colour'] &= np.uint32(0xff000000)
        indices.extend(bytes(-len(indices)%4))
        table.extend(RANGE.pack(key, layer, size, width, len(vertices), len(indices), len(data)))
        vertices.extend(data.tobytes())
        indices.extend(ix)
    return [header, struct.pack('>ii', distance, len(table)//RANGE.size), table, struct.pack('>I', len(vertices)), vertices, struct.pack('>I', len(indices)), indices]


def probe_digest(parts):
    # Match projected_faces.write_archive so IDs from another peel cannot be reused.
    digest = hashlib.sha256()
    compressor = zlib.compressobj(4)
    for part in parts:
        digest.update(compressor.compress(part))
    digest.update(compressor.flush())
    return digest.hexdigest()


def feedback_pack(template, output):
    with ZipFile(template) as source, ZipFile(output, 'x') as dest:
        for filename in source.namelist():
            data = source.read(filename)
            if filename.endswith('terrain.vsh'):
                old = b'ChunkVisibility<0.0 ? vec4(Color.rgb,173./255.) : vec4(0.)'
                if data.count(old) != 1:
                    raise ValueError('Expected the matching projected_faces ID feedback pack')
                data = data.replace(old, b'ChunkVisibility<0.0 && Color.b>=128./255. ? vec4(Color.rgb,1.) : vec4(0.)')
            if filename.endswith('terrain.fsh'):
                old = b'vec4(feedback.rgb,feedback.a>0. ? (172.+float(gl_PrimitiveID & 1))/255. : 0.)'
                if data.count(old) != 1:
                    raise ValueError('Unsupported fragment feedback format')
                data = data.replace(old, b'feedback')
            dest.writestr(filename, data)


def collect(args, view, source, hit, expected_digest):
    before = int(hit.sum())
    new = np.zeros_like(hit)
    height, width = view[7], view[6]
    for suffix in SAMPLE_SUFFIXES:
        frame = str(args.capture) + suffix
        camera = json.loads(Path(frame + '-camera.json').read_text())
        saved = VIEW.pack(*camera['eye'], camera['yaw'], camera['pitch'], camera['verticalFov'], camera['width'], camera['height'], *camera['rotation'], *camera['projection'])
        if saved != VIEW.pack(*view) or camera.get('sourceSha256') != expected_digest:
            raise ValueError('View or tagged input mismatch at ' + frame)
        pre, post = [np.fromfile(frame+'-'+stage+'-original.rgba', '<u4').reshape(height,width) for stage in ('OPAQUE','TRANSLUCENT')]
        depth = np.fromfile(frame + '-OPAQUE-original.f32', '<u4').reshape(height, width)
        if np.any(pre[depth != 0] != 0):
            raise ValueError('Opaque geometry did not use the peel feedback shader at ' + frame)
        changed = pre != post
        encoded = post[changed]
        if np.any((encoded & 0xff800000) != 0xff800000):
            raise ValueError('Unexpected blended ID at ' + frame)
        ids = np.unique(encoded & (ID_BIT-1))
        if ids.size and (ids[0] == 0 or ids[-1] >= len(hit) or hit[ids].any()):
            raise ValueError('Out-of-range or stale quad ID at ' + frame)
        new[ids] = True
    hit |= new
    with args.output.open('xb') as target:
        np.savez_compressed(target, source=source, minimum=args.minimum, count=len(hit)-1, hits=np.packbits(hit), complete=not new.any())
    print(json.dumps(dict(new=int(hit.sum())-before, total=int(hit.sum()), complete=not new.any())), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(dest='mode', required=True)
    pack = modes.add_parser('pack')
    pack.add_argument('template', type=Path)
    pack.add_argument('output', type=Path)
    for name in ('tag','collect','bake'):
        sub = modes.add_parser(name)
        sub.add_argument('source', type=Path)
        sub.add_argument('output', type=Path)
        sub.add_argument('--minimum', required=True, type=float)
        sub.add_argument('--previous', type=Path)
        if name == 'collect':
            sub.add_argument('--capture', required=True, type=Path)
        if name == 'bake':
            sub.add_argument('--bench-output', type=Path, help='Also save the raw PXT1 stream for the paired terrain test')
    args = parser.parse_args()
    if args.mode == 'pack':
        return feedback_pack(args.template, args.output)
    if not np.isfinite(args.minimum) or args.minimum < 0:
        raise ValueError('Invalid minimum horizontal distance')
    loaded = load_view(args.source)
    view, rows = loaded[3:]
    count = sum(size//6 for key, layer, size, *_ in rows if layer==2 and in_band(key, view, args.minimum))
    if count == 0 or count >= ID_BIT:
        raise ValueError('Expected between 1 and 8388607 source quads in the band')
    source = archive_digest(args.source).hex()
    hit, complete = state(args.previous, source, args.minimum, count)
    if args.mode == 'bake':
        if not complete:
            raise ValueError('Capture an empty final peel before baking')
        if args.bench_output and (args.output.resolve() == args.bench_output.resolve() or args.bench_output.exists()):
            raise ValueError('Choose a distinct new benchmark output')
        parts = mesh_parts(loaded, hit, args.minimum, False)
        write_archive(args.output, [loaded[0], *parts])
        if args.bench_output:
            write_archive(args.bench_output, parts)
        return
    if complete:
        raise ValueError('The previous peel is already empty')
    parts = mesh_parts(loaded, hit, args.minimum, True)
    if args.mode == 'collect':
        return collect(args, view, source, hit, probe_digest(parts))
    write_archive(args.output, parts)
    print(archive_digest(args.output).hex())


if __name__ == '__main__':
    main()
