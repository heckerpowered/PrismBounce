"""Compare the pixel centers and 4x4 offset captures from one fixed-view terrain A/B run."""
import argparse
import hashlib
import json
from pathlib import Path

import numpy as np


def compare_captures(directory, tag):
    camera = None
    phase_digests = set()
    results = []
    pose_fields = ('seed', 'eye', 'yaw', 'pitch', 'verticalFov', 'width', 'height', 'renderDistanceChunks', 'depthFar', 'rotation')
    for suffix in [''] + [f'-s{i}' for i in range(16)]:
        prefix = directory / f'{tag}{suffix}'
        frame = json.loads(prefix.with_name(prefix.name + '-camera.json').read_text())
        pose = {field: frame[field] for field in pose_fields}
        if camera is None:
            camera = pose
        if camera != pose or frame['missingInView']:
            raise ValueError(f'Camera or loaded near terrain changed in {prefix.name}')
        shape = (frame['height'], frame['width'])
        for stage in ('OPAQUE', 'TRANSLUCENT'):
            for extension in ('rgba', 'f32'):
                values = []
                hashes = []
                for side in ('original', 'proxy'):
                    path = directory / f'{tag}{suffix}-{stage}-{side}.{extension}'
                    data = path.read_bytes()
                    if len(data) != shape[0] * shape[1] * 4:
                        raise ValueError(f'Incomplete capture in {path}')
                    values.append(np.frombuffer(data, dtype='<u4').reshape(shape))
                    hashes.append(hashlib.sha256(data).hexdigest())
                if extension == 'f32' and stage == 'OPAQUE':
                    depth = values[0].view('<f4')
                    if not np.isfinite(depth).all() or depth.min() != 0 or not 0 < depth.max() <= 1:
                        raise ValueError(f'Invalid terrain and sky depth in {prefix.name}')
                    phase_digests.add(hashes[0])
                results.append(dict(phase=suffix or 'center', stage=stage, format=extension, different_pixels=int(np.count_nonzero(values[0] != values[1])), reference_sha256=hashes[0], proxy_sha256=hashes[1]))
    if len(phase_digests) != 17:
        raise ValueError('Expected 17 distinct reference depth captures')
    return dict(tag=tag, camera=camera, positions=17, samples_per_position=shape[0] * shape[1], results=results)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    parser.add_argument('tag', help='Capture prefix before the optional -sN suffix')
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    audit = compare_captures(args.directory, args.tag)
    args.output.write_text(json.dumps(audit, indent=2))
    raise SystemExit(int(any(row['different_pixels'] for row in audit['results'])))
