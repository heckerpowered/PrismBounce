"""Select higher-resolution relief and wet-surface samples for the normal Overworld."""
import argparse
import json
from pathlib import Path

import numpy as np

from adaptive_surface import BIAS, column_keys, world_xz


def plan(survey, camera):
    r, a, h = survey['r'], survey['az'], survey['top']
    corners = (h[:-1, :-1], h[1:, :-1], h[1:, 1:], h[:-1, 1:])
    relief = np.maximum.reduce(corners) - np.minimum.reduce(corners)
    # Round the focal length upward to the next five pixels. Corner relief guides sampling;
    # it cannot bound an unsampled cliff, tree, or structure in the middle of the cell.
    focal = camera['height'] / (2 * np.tan(np.deg2rad(camera['verticalFov']) / 2))
    forward = np.cos(a[:-1] + np.deg2rad(camera['yaw']))
    if np.any(forward <= 0):
        raise ValueError("Expected a camera-facing polar grid")
    pixels = relief * (5 * np.ceil(focal / 5)) / (r[:-1, None] * forward[None, :])
    levels = np.select([pixels >= 2, pixels >= .95, pixels >= .55], [8, 4, 2], default=1).astype('u1')
    eye = camera['eye']
    rows, cols = np.where(h < 63)
    keys = [column_keys(eye[0] + r[rows] * np.sin(a[cols]), eye[2] + r[rows] * np.cos(a[cols]))]
    for steps in (2, 4, 8):
        rows, cols = np.where(levels == steps)
        for i in range(steps + 1):
            for j in range(steps + 1):
                if i % steps or j % steps:
                    keys.append(column_keys(*world_xz(eye, r, a, rows, cols, j / steps, i / steps)))
    return levels, np.unique(np.concatenate(keys))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('survey', type=Path)
    parser.add_argument('camera_json', type=Path)
    parser.add_argument('output_directory', type=Path)
    args = parser.parse_args()
    camera = json.loads(args.camera_json.read_text())
    with np.load(args.survey, allow_pickle=False) as survey:
        levels, keys = plan(survey, camera)
    output = args.output_directory
    output.mkdir(parents=True, exist_ok=True)
    np.save(output / 'levels.npy', levels)
    np.save(output / 'detail-keys.npy', keys)
    x, z = (keys >> 27) - BIAS, (keys & ((1 << 27) - 1)) - BIAS
    np.column_stack((x, z)).astype('>i4').tofile(output / 'detail.xz')
