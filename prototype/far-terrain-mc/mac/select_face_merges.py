"""Keep original faces wherever a merged rectangle projects over any measured difference.

Calibrates one symmetric perspective camera on the native/merged paired captures from
compare_exact.py. A separate render of the resulting archive must verify the choice.
"""
import argparse
import json
import math
from pathlib import Path
import struct
import sys
import zlib

import numpy as np
from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from merge_faces import RANGE, VERTEX, section_origin
from compare_exact import depth, file, interleave


def maximum_neighbor(grid):
    # A quarter-pixel sample may match any sample strictly less than one final pixel away.
    h, w = grid.shape
    padded = np.pad(grid, 3)
    largest = grid.copy()
    for y in range(-3, 4):
        for x in range(-3, 4):
            if x*x + y*y < 16:
                np.maximum(largest, padded[3+y:3+y+h, 3+x:3+x+w], out=largest)
    return largest


def difference_mask(stock, proxy, shape):
    h, w = shape
    # Eighths express both the pixel center and the four quarter-pixel sample centers exactly.
    changed = np.zeros((h*8, w*8), dtype=bool)
    center = changed[4::8, 4::8]
    for channel in ('-depth-gl.f32', '-opaque.f32'):
        a, b = (depth(p, channel, shape) for p in (stock, proxy))
        center |= a != b
        a, b = (interleave(p, channel, shape) for p in (stock, proxy))
        changed[1::2, 1::2] |= (a > maximum_neighbor(b)) | (b > maximum_neighbor(a)) | ((a == 0) != (b == 0))
    for sample in range(-1, 16):
        suffix = '.png' if sample < 0 else f'-s{sample}.png'
        a, b = (np.asarray(Image.open(file(p, suffix)).convert('RGB'), dtype='i2') for p in (stock, proxy))
        if sample < 0:
            center |= (a != b).any(axis=2)
        else:
            changed[1+2*(sample//4)::8, 1+2*(sample%4)::8] |= (abs(a-b) > 1).any(axis=2)
    return np.pad(changed.cumsum(axis=0, dtype='i4').cumsum(axis=1, dtype='i4'), ((1, 0), (1, 0)))


def merged_rectangles(archive):
    data = zlib.decompress(archive.read_bytes())
    if data[:4] != b'PXM2':
        raise ValueError('Expected a merged PXM2 archive')
    table = 38 + struct.unpack_from('>H', data, 36)[0] + 8
    end = table + struct.unpack_from('>I', data, table - 4)[0] * RANGE.size
    for packed, layer, count, _, offset, _ in RANGE.iter_unpack(data[table:end]):
        if layer == 0:
            faces = np.frombuffer(data, offset=end + 4 + offset, count=count // 6 * 4, dtype=VERTEX).reshape(-1, 4)
            yield faces['pos'][faces['uv'][:, 0, 0] < 0] + section_origin(packed)


def select(stock, proxy, archive):
    camera, other = (json.loads(file(p, '-camera.json').read_text()) for p in (stock, proxy))
    for key in ('eye', 'width', 'height', 'yaw', 'pitch', 'verticalFov', 'seed', 'projectionM22', 'projectionM32'):
        if camera[key] != other[key]:
            raise ValueError('Mismatched camera: ' + key)
    w, h = camera['width'], camera['height']
    mask = difference_mask(stock, proxy, (h, w))
    yaw, pitch = np.radians([camera['yaw'], camera['pitch']])
    forward = np.array([-np.sin(yaw)*np.cos(pitch), -np.sin(pitch), np.cos(yaw)*np.cos(pitch)])
    right = np.array([-np.cos(yaw), 0, -np.sin(yaw)])
    up = np.cross(right, forward)
    focal = (h / 2) / math.tan(math.radians(camera['verticalFov'] / 2))
    excluded = []
    for group in merged_rectangles(archive):
        for vertices in group:
            delta = vertices - camera['eye']
            distance = delta @ forward
            if distance.max() <= 0:
                continue
            if distance.min() > 0:
                x = w/2 + focal * (delta @ right) / distance
                y = h/2 - focal * (delta @ up) / distance
                # Expand projected bounds by one eighth pixel to include raster edge rounding.
                x0, y0 = max(0, math.floor(x.min()*8)-1), max(0, math.floor(y.min()*8)-1)
                x1, y1 = min(w*8, math.ceil(x.max()*8)+2), min(h*8, math.ceil(y.max()*8)+2)
                if x0 >= x1 or y0 >= y1 or mask[y1,x1]-mask[y0,x1]-mask[y1,x0]+mask[y0,x0] == 0:
                    continue
            excluded.append(np.concatenate((vertices.min(axis=0), vertices.max(axis=0))).astype(int).tolist())
    return excluded


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    for arg in ('stock', 'proxy', 'archive', 'output'):
        p.add_argument(arg, type=Path)
    args = p.parse_args()
    exclusions = select(args.stock, args.proxy, args.archive)
    with args.output.open('x') as f:
        json.dump(exclusions, f, separators=(',', ':'))
    print(f'Kept {len(exclusions)} rectangles split at the reference camera')
