"""Extract only the fixed foreground and render state. Never carry an archived far draw forward."""
import argparse
from pathlib import Path
import shutil
import numpy as np
from stream import fluids


def extract(capture, output):
    output.mkdir(parents=True, exist_ok=False)
    names = [f'{layer}{program}.glsl' for layer in ('active', 'fluid') for program in (35632, 35633)]
    names.extend(p.name for p in capture.glob('atlas1-*-*-*'))
    for phase in range(17):
        name = 'canonical' if phase == 0 else f'canonical-s{phase-1}'
        names.extend(f'{name}-_uniform_00_0{i}.bin' for i in range(1, 5))
        names.append(f'{name}-light0-0-16-16')
        for kind in ('foreground', 'background'):
            names.append(next(capture.glob(f'{name}-{kind}-0-*-*')).name)
    for name in names:
        shutil.copyfile(capture / name, output / name)
    rows = []
    with (output / 'live.vbo').open('wb') as buffer:
        for pos, vertices in fluids(capture / 'original-water.bin'):
            if pos[3] != 3:
                continue
            rows.append((*pos, len(vertices) // 112, buffer.tell() // 112))
            buffer.write(vertices)
    np.asarray(rows, '<i4').tofile(output / 'live.tbl')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('capture', type=Path)
    parser.add_argument('output', type=Path)
    extract(**vars(parser.parse_args()))
