"""Combine fixed-view terrain draws with bit-identical vertex shader inputs."""
import numpy as np

from bake_outer import VERTEX, packed_origin
from batch_outer_layers import merge
from projected_faces import origin


def batch_fixed_view(parts, eye, anchor, inner_keys):
    """Return indexed draws at a common block origin, or None if rebasing changes the locked view.

    All input parts must belong to an outer ring behind the inner draws in section sort order.
    The caller supplies an integer anchor outside the inner geometry. The output is valid for
    this camera block position and the vanilla terrain vertex shader.
    """
    key = packed_origin(*anchor)
    camera_block = np.floor(eye).astype(np.int64)
    anchor_offset = (np.asarray(anchor) - camera_block).astype(np.float32)

    def distance_squared(section_key):
        center = np.asarray(origin(section_key)) + 8 - eye
        return center @ center

    max_inner = max(map(distance_squared, inner_keys), default=-1)
    if key in inner_keys or distance_squared(key) <= max_inner:
        return None
    if any(part.layer not in (0, 1) or part.width == 0 or distance_squared(part.key) <= max_inner for part in parts):
        return None

    groups = [[], []]
    for part in sorted(parts, key=lambda p: distance_squared(p.key)):
        local = np.frombuffer(part.vertices, VERTEX)["pos"]
        section_offset = (np.asarray(origin(part.key)) - camera_block).astype(np.float32)
        relative = local + section_offset
        moved = (relative.astype(np.float64) - anchor_offset).astype(np.float32)
        # The shader adds CameraOffset after this first float32 addition.
        if not np.array_equal((moved + anchor_offset).view(np.uint32), relative.view(np.uint32)):
            return None
        groups[part.layer].append((part, moved))

    rows = []
    for group in groups:
        if len(group) == 1:
            rows.append(group[0][0].row())
        elif group:
            part = merge(group)
            rows.append((key, part.layer, part.count, part.width, part.vertices, part.indices))
    return rows
