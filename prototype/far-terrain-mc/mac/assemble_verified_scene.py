"""Append the captured, sample-verified outer ranges to their original inner mesh."""
import argparse
from hashlib import sha256
from pathlib import Path
import struct
import zlib

from bake_outer import extend, RANGE


def ranges(path):
    raw = memoryview(zlib.decompress(path.read_bytes()))
    if raw[:5] != b'PXT1\0':
        raise ValueError(f'Expected an indexed terrain archive in {path}')
    offset = 7 + int.from_bytes(raw[5:7], 'big')
    radius, count = struct.unpack_from('>ii', raw, offset)
    if radius != 3200 or count < 0:
        raise ValueError(f'Unexpected view radius or range count in {path}')
    start = offset + 8
    end = start + count * RANGE.size
    vertex_start = end + 4
    vertex_bytes = int.from_bytes(raw[end:vertex_start], 'big')
    index_start = vertex_start + vertex_bytes + 4
    index_bytes = int.from_bytes(raw[index_start-4:index_start], 'big')
    if index_start + index_bytes != len(raw):
        raise ValueError(f'Incomplete range data in {path}')
    for key, layer, n, width, vertex_offset, index_offset, vertices in RANGE.iter_unpack(raw[start:end]):
        if min(vertex_offset, index_offset, n, vertices) < 0 or width not in (2, 4) or n % 3:
            raise ValueError(f'Invalid indexed range in {path}')
        if vertex_offset + vertices * 28 > vertex_bytes or index_offset + n * width > index_bytes:
            raise ValueError(f'Range extends outside its buffer in {path}')
        v = vertex_start + vertex_offset
        i = index_start + index_offset
        yield key, layer, n, width, raw[v:v + vertices * 28], raw[i:i + n * width]


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('inner', type=Path)
    parser.add_argument('output', type=Path, help='A new fixed-view scene')
    parser.add_argument('parts', nargs='+', type=Path, help='Native band, native patches, then adaptive field')
    args = parser.parse_args()
    extend(args.inner.read_bytes(), args.output, 3200, (item for path in args.parts for item in ranges(path)))
    print(sha256(args.output.read_bytes()).hexdigest())
