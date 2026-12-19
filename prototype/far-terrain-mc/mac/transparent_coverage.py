"""Test projected translucent quad bounds against 17 fixed-view opaque depth buffers."""
import math
from pathlib import Path

import numpy as np

try:
    from numba import njit
except ImportError:
    def njit(function):
        return function


def read_opaque_depth(prefix, camera, phases):
    height, width = camera['height'], camera['width']
    subpixels = np.empty((height * 4, width * 4), dtype='f4')
    for phase, suffix in enumerate(phases, -1):
        path = Path(str(prefix) + suffix + '-opaque.f32')
        raw = np.fromfile(path, '<f4').reshape(height, width)[::-1].astype('f8')
        if np.any(~np.isfinite(raw) | (raw < 0) | (raw > 1)):
            raise ValueError(f'Invalid reversed depth at {path}')
        depth = np.where(raw == 0, np.inf, camera['projectionM32'] / (2 * raw + (camera['projectionM22'] - 1))).astype('f4')
        if phase == -1:
            center = depth
        else:
            subpixels[phase // 4::4, phase % 4::4] = depth
    rotation = np.asarray(camera['rotation'], dtype=float).reshape(4, 4).T
    projection = np.asarray(camera['projection'], dtype=float).reshape(4, 4).T
    return np.asarray(camera['eye']), np.ascontiguousarray(projection @ rotation), center, subpixels


@njit
def _has_visible_sample(left, right, top, bottom, near, depth, scale):
    height, width = depth.shape
    # Allow 0.04 px for rasterizer snapping and 0.25 blocks for depth conversion.
    x0 = max(0, math.ceil((left - .04) * scale - .5))
    x1 = min(width - 1, math.floor((right + .04) * scale - .5))
    y0 = max(0, math.ceil((top - .04) * scale - .5))
    y1 = min(height - 1, math.floor((bottom + .04) * scale - .5))
    for y in range(y0, y1 + 1):
        for x in range(x0, x1 + 1):
            if near <= depth[y, x] + .25:
                return True
    return False


@njit
def visible_quads(positions, origin_x, origin_y, origin_z, eye, matrix, center, subpixels):
    height, width = center.shape
    visible = np.zeros(len(positions), np.bool_)
    for face, vertices in enumerate(positions):
        left = top = near = 1e30
        right = bottom = -1e30
        for vertex in vertices:
            x = vertex[0] + origin_x - eye[0]
            y = vertex[1] + origin_y - eye[1]
            z = vertex[2] + origin_z - eye[2]
            depth = matrix[3, 0]*x + matrix[3, 1]*y + matrix[3, 2]*z + matrix[3, 3]
            if depth <= .1:
                visible[face] = True
                break
            u = .5 * width * (1 + (matrix[0, 0]*x + matrix[0, 1]*y + matrix[0, 2]*z + matrix[0, 3]) / depth)
            v = .5 * height * (1 - (matrix[1, 0]*x + matrix[1, 1]*y + matrix[1, 2]*z + matrix[1, 3]) / depth)
            left, right = min(left, u), max(right, u)
            top, bottom = min(top, v), max(bottom, v)
            near = min(near, depth)
        if not visible[face]:
            visible[face] = _has_visible_sample(left, right, top, bottom, near, center, 1) or _has_visible_sample(left, right, top, bottom, near, subpixels, 4)
    return visible


def filter_translucent(quads, indices, width, keep):
    if keep.all():
        return quads, indices, width
    if width:
        original = np.frombuffer(indices, dtype='<u' + str(width)).reshape(-1, 6)
        owners = original[:, 0].astype('i8') // 4
        if len(original) != len(quads) or np.any(owners >= len(quads)) or np.any(original // 4 != owners[:, None]):
            raise ValueError('Expected independent translucent quad indices')
        selected = keep[owners]
        remap = np.cumsum(keep, dtype='i8') - 1
        compact = remap[owners[selected], None] * 4 + (original[selected] & 3)
        indices = compact.astype('<u' + str(width)).tobytes()
    return quads[keep], indices, width
