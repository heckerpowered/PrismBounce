"""Bound the potential contribution of an added ring with the prefix held fixed."""
import argparse
import json
from pathlib import Path

import numpy as np

from report import read_frame, read_live, rows, tag


def camera_rays(camera, phase):
    width, height = camera['width'], camera['height']
    rotation = np.asarray(camera['rotation'], '<f4').astype(float).reshape(4, 4).T
    projection = np.asarray(camera['projection'], '<f4').astype(float).reshape(4, 4).T
    inv = np.linalg.inv(rotation[:3, :3])
    px, py, twice_near = projection[0, 0], projection[1, 1], projection[2, 3]
    if not np.array_equal(projection, [[px, 0, 0, 0], [0, py, 0, 0], [0, 0, 1, twice_near], [0, 0, -1, 0]]) or not min(px, py, twice_near) > 0:
        raise ValueError('Expected a symmetric infinite reversed-Z projection')
    if not np.array_equal(rotation[:3, 3], [0, 0, 0]) or not -65 <= camera['eye'][1] <= 333:
        raise ValueError('Expected camera-relative coordinates with the eye inside the world height interval')
    col = inv[:, 0] * (2 / (width * px))
    row = inv[:, 1] * (-2 / (height * py))
    shift_x = 0 if phase == 0 else ((phase - 1) % 4 - 1.5) / 4
    shift_y = 0 if phase == 0 else ((phase - 1) // 4 - 1.5) / 4
    # The first GL readback row is the bottom row. Keep that order to
    # compare the mask directly against raw pixel and depth changes.
    x = np.arange(width) + .5 + shift_x - width / 2
    y = height / 2 - np.arange(height) - .5 + shift_y
    rays = col * x[None, :, None] + row * y[:, None, None] - inv[:, 2]
    return rays, np.abs(col) + np.abs(row), twice_near / 2


def radial_limit(camera, phase, opaque, padded):
    """Upper horizontal reach in blocks, including ties with the existing opaque layer."""
    rays, spread, near = camera_rays(camera, phase)
    # A diagnostic with the horizon raster guard and the larger near-mesh
    # depth allowance. It does not certify unmodelled projection or geometry.
    pad = .073 * spread + 8e-6 if padded else np.zeros(3)
    z = opaque.view('<f4').astype(float)
    if not np.isfinite(z).all() or (z < 0).any() or (z > 1).any():
        raise ValueError('Expected finite depth values in [0, 1]')
    if padded:
        z -= 8 * np.finfo('f').eps
    # Parameter t is forward camera depth. Bound t by opaque Z and by
    # the slab exit. If a ray can be horizontal the latter is infinite.
    limit = np.divide(near, z, out=np.full_like(z, np.inf), where=z > 0)
    eye = camera['eye'][1]
    vertical = rays[..., 1].ravel()
    for speed, distance in ((vertical - pad[1], 333 - eye), (-vertical - pad[1], eye + 65)):
        active = speed > 0
        limit[active] = np.minimum(limit[active], distance / speed[active])
    horizontal = np.hypot(np.abs(rays[..., 0]) + pad[0], np.abs(rays[..., 2]) + pad[2]).ravel()
    return limit * horizontal


def evaluate(prefix, radii, larger, redraw=None):
    camera = json.loads((prefix / 'canonical-camera.json').read_text())
    width, height = camera['width'], camera['height']
    size = width * height
    if larger:
        other = json.loads((larger / 'canonical-camera.json').read_text())
        if any(camera[k] != other[k] for k in ('seed', 'engine', 'width', 'height', 'rotation', 'projection', 'eye')):
            raise ValueError('Expected matching camera, version and seed')
    totals = np.zeros((2, len(radii)), dtype=np.int64)
    changes = np.zeros((2, 2, 3), dtype=np.int64)
    if redraw:
        if not larger:
            raise ValueError('A prefix replay requires the larger capture')
        phases = rows(redraw / 'source.csv')
        if [int(entry['phase']) for entry in phases] != list(range(17)):
            raise ValueError('The prefix replay needs all 17 phases')
        controlled = np.zeros_like(changes)
    for phase in range(17):
        stem = tag(phase)
        color, depth = read_frame(prefix, stem + '-OPAQUE', 'original', size)
        limits = [radial_limit(camera, phase, depth, padded) for padded in (False, True)]
        for i, limit in enumerate(limits):
            totals[i] += [np.count_nonzero(limit >= r) for r in radii]
        if not larger:
            continue
        same = np.ones(size, dtype=bool)
        for kind in ('background', 'foreground'):
            name = f'{stem}-{kind}-0-{width}-{height}'
            same &= read_live(prefix, name, size) == read_live(larger, name, size)
        for layer, kind in enumerate(('OPAQUE', 'TRANSLUCENT')):
            name = stem + '-' + kind
            before, old = (color, depth) if layer == 0 else read_frame(prefix, name, 'original', size)
            after, new = read_frame(larger, name, 'original', size)
            changed = same & ((before != after) | (old != new))
            if redraw:
                # Only distinguish state-dependent changes. Never replace
                # the requested seed-vs-original comparison with this replay.
                rgb, z = read_frame(redraw, name, 'proxy', size)
                layer_name = ('opaque', 'composite')[layer]
                if any(int(phases[phase][layer_name + key]) != np.count_nonzero(diff) for key, diff in (('_rgba8', rgb != after), ('_d32', z != new))):
                    raise ValueError('Prefix replay was measured against a different frame')
                remaining = (rgb != after) | (z != new)
                if np.any(same & ((old != z) | ((old == 0) & (before != rgb)))):
                    raise ValueError('Prefix replay changed depth or background. Check the source and camera')
            for index, subset in enumerate((changed & (old == 0) & (new != 0), changed & (old != 0))):
                # A model may extend slightly outside its chunk. The draw
                # domain already includes the chunk's circumscribed radius.
                changes[layer, index] += [np.count_nonzero(subset)] + [np.count_nonzero(subset & (limit < radii[0] - 2)) for limit in limits]
                if redraw:
                    active = subset & remaining
                    controlled[layer, index] += [np.count_nonzero(active), np.count_nonzero(active & (z != new)), np.count_nonzero(active & (limits[1] < radii[0] - 2))]
            if redraw and np.any(same & ~changed & remaining):
                raise ValueError('Redrawing the prefix introduced new differences')
    result = dict(samples_per_layer=17 * size, radial_blocks=radii, ideal=totals[0].tolist(), guarded=totals[1].tolist())
    if larger:
        fields = ('samples', 'outside_ideal', 'outside_guarded')
        result['at_same_foreground'] = {
            layer: {name: dict(zip(fields, entry.tolist())) for name, entry in zip(('new_hit', 'changed_old_hit'), rows)}
            for layer, rows in zip(('opaque', 'composite'), changes)
        }
    if redraw:
        fields = ('samples', 'depth', 'outside_guarded')
        result['remaining_with_common_state'] = {
            layer: {name: dict(zip(fields, entry.tolist())) for name, entry in zip(('new_hit', 'changed_old_hit'), data)}
            for layer, data in zip(('opaque', 'composite'), controlled)
        }
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('prefix', type=Path, help='raw original prefix readbacks')
    parser.add_argument('radii', type=int, nargs='+', help='prefix radius in blocks, then increasing probe radii')
    parser.add_argument('--larger', type=Path, help='independently generated larger original readbacks')
    parser.add_argument('--redraw', type=Path, help='optional source readbacks of an exact prefix rendered against the larger reference state')
    args = parser.parse_args()
    if args.radii[0] <= 0 or args.radii != sorted(set(args.radii)):
        parser.error('radii must be positive and strictly increasing')
    print(json.dumps(evaluate(args.prefix, args.radii, args.larger, args.redraw), indent=2))
