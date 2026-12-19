"""Merge compatible opaque unit faces in an exact Minecraft 26.3 section archive.

Generate the matching resource pack from the same version's client JAR. PXM2
pins its terrain shaders by content. The original PXM1 remains usable as-is.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import struct
import tempfile
import zlib
from zipfile import ZipFile, ZIP_DEFLATED

import numpy as np

VERTEX = np.dtype([('pos', '<f4', 3), ('color', '<u4'), ('uv', '<f4', 2), ('light', '<u4')])
RANGE = struct.Struct('>qBiBii')
SHADER_ROOT = 'assets/minecraft/shaders/'
SHADERS = ('core/terrain.vsh', 'core/terrain.fsh', 'include/texture_sampling.glsl')


def replace_once(source, old, new):
    if source.count(old) != 1:
        raise ValueError('Unsupported Minecraft terrain shader: ' + old)
    return source.replace(old, new)


def make_pack(client, path):
    with ZipFile(client) as jar:
        vert, frag, sampling = (jar.read(SHADER_ROOT + name).decode() for name in SHADERS)
    for name, qualifier in [('vert', 'out'), ('frag', 'in')]:
        varyings = f"""
layout(location = 5) flat {qualifier} ivec3 faceTile;
layout(location = 6) {qualifier} vec3 eyePosition;
vec3 faceAxis(int code) {{
    vec3 axis = vec3(0.0);
    axis[code / 2] = (code % 2 == 0) ? 1.0 : -1.0;
    return axis;
}}
"""
        if name == 'vert':
            vert = replace_once(vert, 'void main()', varyings + '\nvoid main()')
        else:
            frag = replace_once(frag, 'vec4 calculateFinalColor(vec4 color)', varyings + '\nvec4 calculateFinalColor(vec4 color, vec2 distances)')
    vert = replace_once(vert, 'texCoord0 = UV0;', '''texCoord0 = UV0;
    faceTile = ivec3(-1, 0, 0);
    eyePosition = pos;
    if (UV0.x < 0.0) {
        int u = int(-UV0.x) - 1;
        int v = int(UV0.y) - 1;
        faceTile = ivec3(u / 16, v / 8, (u % 16) * 8 + v % 8);
        texCoord0 = vec2(dot(Position, faceAxis((u % 16) & 7)), dot(Position, faceAxis(v % 8)));
    }''')
    # Preserve both 26.3 filters, supplying continuous gradients across tile boundaries.
    start = 'vec4 sampleRGSS(sampler2D source, vec2 uv, vec2 pixelSize)'
    decl = 'vec4 sampleRGSSGrad(sampler2D source, vec2 uv, vec2 pixelSize, vec2 du, vec2 dv)'
    prefix = start + ' {\n    vec2 du = dFdx(uv);\n    vec2 dv = dFdy(uv);'
    sampling = replace_once(sampling, prefix, decl + ' {')
    sampling = replace_once(sampling, '\n#endif', '\n' + start + ' {\n    return sampleRGSSGrad(source, uv, pixelSize, dFdx(uv), dFdy(uv));\n}\n\n#endif')
    frag = replace_once(frag, 'color, sphericalVertexDistance, cylindricalVertexDistance,', 'color, distances.x, distances.y,')
    frag = replace_once(frag, 'void main()', '''vec2 faceDistances(vec3 p) {
    return vec2(fog_spherical_distance(p), fog_cylindrical_distance(p));
}

// Reconstruct the original two triangles' fog interpolation within each unit face.
vec2 tiledFog(vec2 t) {
    vec3 u = faceAxis((faceTile.z / 8) & 7);
    vec3 v = faceAxis(faceTile.z & 7);
    if ((faceTile.z & 64) != 0) { t.x = 1.0 - t.x; u = -u; }
    vec3 p = eyePosition - t.x * u - t.y * v;
    vec2 middle = t.x >= t.y ? faceDistances(p + u) : faceDistances(p + v);
    return (1.0 - max(t.x, t.y)) * faceDistances(p) + abs(t.x - t.y) * middle + min(t.x, t.y) * faceDistances(p + u + v);
}

void main()''')
    stock = 'vec4 color = (UseRgss == 1 ? sampleRGSS(Sampler0, texCoord0, 1.0f / TextureSize) : sampleNearest(Sampler0, texCoord0, 1.0f / TextureSize)) * vertexColor;'
    frag = replace_once(frag, stock, '''vec2 distances = vec2(sphericalVertexDistance, cylindricalVertexDistance);
    vec4 color;
    if (faceTile.x >= 0) {
        vec2 pixel = 1.0 / TextureSize;
        vec2 tileSize = 16.0 * pixel;
        vec2 t = fract(texCoord0);
        vec2 uv = vec2(faceTile.xy) * pixel + t * tileSize;
        vec2 du = dFdx(texCoord0) * tileSize, dv = dFdy(texCoord0) * tileSize;
        color = (UseRgss == 1 ? sampleRGSSGrad(Sampler0, uv, pixel, du, dv) : sampleNearest(Sampler0, uv, pixel, du, dv, sqrt(du*du + dv*dv))) * vertexColor;
        distances = tiledFog(t);
    } else {
        ''' + stock.replace('vec4 color =', 'color =') + '''
    }''')
    frag = replace_once(frag, 'calculateFinalColor(color);', 'calculateFinalColor(color, distances);')
    digest = hashlib.sha256()
    with ZipFile(path, 'w', ZIP_DEFLATED) as pack:
        pack.writestr('pack.mcmeta', json.dumps({'pack': {'description': 'Prism 26.3 tiled exact faces', 'min_format': [97, 0], 'max_format': [97, 1]}}))
        for name, source in zip(SHADERS, (vert, frag, sampling)):
            data = source.encode()
            pack.writestr(SHADER_ROOT + name, data)
            digest.update(hashlib.sha256(data).digest())
    return digest.digest()


def merge_section(faces, atlas, origin, keep_split, subdivide=frozenset()):
    pos, uv = faces['pos'], faces['uv'] * atlas
    lo, hi = pos.min(axis=1), pos.max(axis=1)
    span = hi - lo
    integral = np.all(pos == np.floor(pos), axis=(1, 2))
    inside = np.all((lo >= 0) & (hi <= 16), axis=1)
    uvlo = uv.min(axis=1)
    uvmatch = np.all(uv == np.floor(uv), axis=(1, 2)) & np.all(uv.max(axis=1) - uvlo == 16, axis=1)
    uvmatch &= np.all((uvlo >= 0) & (uvlo + 16 <= atlas), axis=1)
    uniform = np.all(faces['light'] == faces['light'][:, :1], axis=1) & np.all(faces['color'] == faces['color'][:, :1], axis=1)
    keep = np.ones(len(faces), dtype=bool)
    out = faces.copy()
    for axis in range(3):
        a, b = (axis + 1) % 3, (axis + 2) % 3
        flat = (span[:, axis] == 0) & (lo[:, axis] == np.floor(lo[:, axis])) & inside
        unit = flat & integral & (span[:, a] == 1) & (span[:, b] == 1)
        ids = np.flatnonzero(unit)
        if not len(ids):
            continue
        # A layer may have overlapping models. Leave every multiply covered cell alone.
        occupied = np.zeros((17, 16, 16), dtype='i4')
        ijk = lo[ids].astype(int)
        np.add.at(occupied, (ijk[:, axis], ijk[:, a], ijk[:, b]), 1)
        for i in np.flatnonzero(flat & ~unit):
            low, high = np.floor(lo[i]).astype(int), np.ceil(hi[i]).astype(int)
            occupied[low[axis], low[a]:high[a], low[b]:high[b]] += 1
        mask = (occupied[ijk[:, axis], ijk[:, a], ijk[:, b]] == 1) & uniform[ids] & uvmatch[ids]
        ids = ids[mask]
        if not len(ids):
            continue
        corners = ((pos[ids, :, a] - lo[ids, a, None]) + 2 * (pos[ids, :, b] - lo[ids, b, None])).astype(int)
        uvbits = ((uv[ids] - uvlo[ids, None]) / 16)
        good = (np.all(np.sort(corners, axis=1) == np.arange(4), axis=1) &
                ((corners[:, 0] ^ corners[:, 2]) == 3) & np.all(uvbits == np.floor(uvbits), axis=(1, 2)))
        ids, corners, uvbits = ids[good], corners[good], uvbits[good].astype(int)
        if not len(ids):
            continue
        canonical = np.take_along_axis(uvbits, np.argsort(corners, axis=1)[:, :, None], axis=1)
        da, db = canonical[:, 1] - canonical[:, 0], canonical[:, 2] - canonical[:, 0]
        good = ((abs(da).sum(axis=1) == 1) & (abs(db).sum(axis=1) == 1) & ((da * db).sum(axis=1) == 0) &
                np.all(canonical[:, 3] == canonical[:, 0] + da + db, axis=1))
        ids, da, db, corners, uvbits = ids[good], da[good], db[good], corners[good], uvbits[good]
        if not len(ids):
            continue
        dirs = np.where(da != 0, 2*a + (da < 0), 2*b + (db < 0))
        other_diagonal = uvbits[:, 0, 0] ^ uvbits[:, 0, 1]
        ucode = uvlo[ids, 0].astype(int) * 16 + 8 * other_diagonal + dirs[:, 0]
        vcode = uvlo[ids, 1].astype(int) * 8 + dirs[:, 1]
        winding = np.cross(pos[ids, 1] - pos[ids, 0], pos[ids, 2] - pos[ids, 0])[:, axis]
        keys = np.stack([ucode, vcode, winding.astype(int), faces['color'][ids, 0], faces['light'][ids, 0]], axis=1)
        _, classes = np.unique(keys, axis=0, return_inverse=True)
        grid = np.full((17, 16, 16), -1)
        local = lo[ids].astype(int)
        grid[local[:, axis], local[:, b], local[:, a]] = np.arange(len(ids))
        for plane, y, x in zip(*np.nonzero(grid >= 0)):
            cells = grid[plane]
            first = cells[y, x]
            if first < 0:
                continue
            cls = classes[first]
            x1, y1 = x+1, y+1
            while x1 < 16 and cells[y, x1] >= 0 and classes[cells[y, x1]] == cls:
                x1 += 1
            while y1 < 16:
                row = cells[y1, x:x1]
                if np.any(row < 0) or not np.all(classes[row] == cls):
                    break
                y1 += 1
            if x1 == x+1 and y1 == y+1:
                continue
            rectangles = [(x, y, x1, y1)]
            while rectangles:
                ax, ay, bx, by = rectangles.pop()
                block = cells[ay:by, ax:bx]
                first = block[0, 0]
                face = ids[first]
                low = lo[face].astype(int) + origin
                high = low.copy()
                high[a] += bx-ax
                high[b] += by-ay
                bounds = (*low, *high)
                if (bx-ax == 1 and by-ay == 1) or bounds in keep_split:
                    block[:] = -1
                    continue
                if bounds in subdivide:
                    if bx-ax >= by-ay:
                        cut = (ax+bx)//2
                        rectangles.extend(((ax, ay, cut, by), (cut, ay, bx, by)))
                    else:
                        cut = (ay+by)//2
                        rectangles.extend(((ax, ay, bx, cut), (ax, cut, bx, by)))
                    continue
                keep[ids[block]] = False
                keep[face] = True
                block[:] = -1
                out['pos'][face, :, a] = ax + (corners[first] & 1) * (bx-ax)
                out['pos'][face, :, b] = ay + (corners[first] >> 1) * (by-ay)
                out['uv'][face] = (-1 - ucode[first], 1 + vcode[first])
    return out[keep]


def section_origin(packed):
    x = packed >> 38
    y = ((packed & 0xfff) ^ 0x800) - 0x800
    z = (((packed >> 12) & 0x3ffffff) ^ 0x2000000) - 0x2000000
    return np.array([x, y, z])


def convert(source, staged, digest, keep_split, subdivide=frozenset()):
    raw = memoryview(zlib.decompress(source.read_bytes()))
    if raw[:4] != b'PXM1':
        raise ValueError('Expected an original PXM1 section archive')
    header = 6 + struct.unpack_from('>H', raw, 4)[0]
    config = bytes(raw[6:header]).decode('ascii').split('/')
    if config[0] != '26.3':
        raise ValueError('Expected 26.3 block vertices')
    atlas = np.array([int(n) for n in config[3].split('x')], dtype='f4')
    if atlas.shape != (2,) or np.any(atlas < 16) or np.any(atlas > 65536):
        raise ValueError("Invalid atlas dimensions")
    count = struct.unpack_from('>I', raw, header + 4)[0]
    table = header + 8
    start = table + count * RANGE.size + 4
    vertsize = struct.unpack_from('>I', raw, start-4)[0]
    index_start = start + vertsize
    if index_start + 4 > len(raw) or index_start + 4 + struct.unpack_from('>I', raw, index_start)[0] != len(raw):
        raise ValueError('Invalid section buffer lengths')
    draws, vertices = bytearray(), bytearray()
    before = after = 0
    for origin, layer, indices, width, offset, index_offset in RANGE.iter_unpack(raw[table:start-4]):
        if layer not in (0, 1, 2) or width not in (0, 2, 4) or indices <= 0 or indices % 6 or offset < 0 or offset + (indices // 6)*112 > vertsize:
            raise ValueError('Invalid section draw')
        num = indices // 6
        data = raw[start+offset:start+offset+num*112]
        vertex_offset = len(vertices)
        if layer == 0 and width == 0:
            faces = np.frombuffer(data, dtype=VERTEX).reshape(num, 4)
            merged = merge_section(faces, atlas, section_origin(origin), keep_split, subdivide)
            vertices.extend(merged.tobytes())
            size = len(merged)
        else:
            vertices.extend(data)
            size = num
        draws.extend(RANGE.pack(origin, layer, size*6, width, vertex_offset, index_offset))
        before += num
        after += size
    comp = zlib.compressobj()
    for part in (b'PXM2', digest, raw[4:table], draws, struct.pack('>I', len(vertices)), vertices, raw[index_start:]):
        staged.write(comp.compress(part))
    staged.write(comp.flush())
    print(f'Archive quads: {before:,} -> {after:,}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('archive', 'client_jar', 'output', 'pack'):
        parser.add_argument(name, type=Path)
    parser.add_argument('--keep-split', type=Path, help='JSON array of rectangle bounds [minX,minY,minZ,maxX,maxY,maxZ] to retain as original faces')
    parser.add_argument('--subdivide', type=Path, help='Bisect these rejected rectangle bounds before retrying smaller merges')
    args = parser.parse_args()
    subdivide = {tuple(bounds) for bounds in json.loads(args.subdivide.read_text())} if args.subdivide else set()
    keep_split = {tuple(bounds) for bounds in json.loads(args.keep_split.read_text())} if args.keep_split else set()
    if args.output.exists() or args.pack.exists() or args.output.resolve() == args.pack.resolve():
        parser.error('Choose two distinct, new output paths')
    with tempfile.TemporaryDirectory(dir=args.pack.parent) as work, tempfile.TemporaryDirectory(dir=args.output.parent) as cache:
        pack = Path(work) / 'face-repeat.zip'
        digest = make_pack(args.client_jar, pack)
        archive = Path(cache) / 'merged.pxm'
        with archive.open('wb') as staged:
            convert(args.archive, staged, digest, keep_split, subdivide)
        # Publish complete files without replacing existing archives or resource packs.
        os.link(pack, args.pack)
        try:
            os.link(archive, args.output)
        except OSError:
            args.pack.unlink()
            raise


if __name__ == '__main__':
    main()
