"""Assemble the native draw stream for a single input scene, retaining the active fluid order."""
import argparse
import json
from pathlib import Path
import struct
import sys

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
sys.path.insert(1, str(Path(__file__).resolve().parents[2]))
from archive_io import read
from projected_faces import origin

QUAD_BYTES = 112
FLUID = struct.Struct('>6i')


def active_quads(source, active):
    locations = {}
    for name in json.loads((source / 'pages.json').read_text()):
        header, distance, rows = read(source / name)
        for key, layer, count, width, data, order in rows:
            if layer == 2:
                continue
            pos = (*origin(key), layer)
            if pos not in active:
                continue
            if pos in locations or active[pos] != count or count % 6 or len(data) != count // 6 * QUAD_BYTES:
                raise ValueError(f'Invalid quad range at {pos}')
            if width:
                indices = np.frombuffer(order, '<u' + str(width)).reshape(-1, 6)
                if not np.all(indices == 4 * np.arange(len(indices))[:, None] + [0, 1, 2, 2, 3, 0]):
                    raise ValueError('Expected native quad winding')
            locations[pos] = data
    if len(locations) != len(active):
        raise ValueError('Missing active geometry')
    return locations


def fluids(path):
    """The index stream sorts whole quads. Live translucent draws remain barriers between far draws."""
    with Path(path).open('rb') as file:
        while header := file.read(FLUID.size):
            x, y, z, live, count, width = FLUID.unpack(header)
            if live not in (0, 1) or count <= 0 or count % 6 or width not in (0, 2, 4):
                raise ValueError('Invalid fluid range')
            n = count // 6
            data = np.frombuffer(file.read(n * QUAD_BYTES), 'u1').reshape(n, QUAD_BYTES)
            if width:
                indices = np.frombuffer(file.read(count * width), '<u' + str(width)).reshape(n, 6)
                order = indices[:, 0] // 4
                if not np.array_equal(np.sort(order), np.arange(n)) or not np.all(indices == 4 * order[:, None] + [0, 1, 2, 2, 3, 0]):
                    raise ValueError('Unexpected sorted fluid indices')
                data = data[order]
            yield (x, y, z, 2 + live), data.tobytes()


def assemble(source, stream, destination):
    rows = np.fromfile(str(stream) + '-draws.bin', '>i4').reshape(-1, 5)
    active = {tuple(map(int, r[:4])): int(r[4]) for r in rows if r[3] < 2}
    geometry = active_quads(source, active)
    destination.mkdir(parents=True, exist_ok=False)
    ranges = []
    with (destination / 'source.vbo').open('wb') as output:
        def append(key, data):
            ranges.append((*key, len(data) // QUAD_BYTES, output.tell() // QUAD_BYTES))
            output.write(data)
        for pos in sorted(active, key=lambda key: key[3]):
            append(pos, geometry[pos])
        for pos, data in fluids(str(stream) + '-water.bin'):
            append(pos, data)
    np.asarray(ranges, '<i4').tofile(destination / 'source.tbl')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path, help='PXT quad pages and pages.json for this scene')
    parser.add_argument('stream', type=Path, help='prefix of its active draws and sorted fluids')
    parser.add_argument('destination', type=Path)
    assemble(**vars(parser.parse_args()))
