"""Adapt captured native Minecraft section quads to a renderer-owned triangle scene."""
from dataclasses import dataclass
import json
import math
import struct
from pathlib import Path

Vec3 = tuple[float, float, float]

@dataclass(frozen=True)
class Surface:
    layer: str
    atlas: str | None
    sprite: str | None
    tint_argb: int
    flags: int
    state_emission: int
    quad_emission: int

@dataclass(frozen=True)
class Triangle:
    positions: tuple[Vec3, Vec3, Vec3]
    uv: tuple[tuple[float, float], tuple[float, float], tuple[float, float]]
    surface: Surface

@dataclass(frozen=True)
class Node:
    lower: Vec3
    upper: Vec3
    left: int
    right: int
    first: int
    count: int

def section_triangles(capture: dict):
    if capture["schema"] != 1:
        raise ValueError("Unsupported capture schema")
    origin = capture["sectionOrigin"]
    if len(origin) != 3 or not all(isinstance(v, int) for v in origin):
        raise ValueError("Invalid section origin")
    for draw in capture["draws"]:
        if draw["kind"] == "fluid" and not draw.get("vertices"):
            raise ValueError("Fluid draw requires decoded UVs and positions")
        vertices = draw["vertices"]
        if not vertices or len(vertices) % 4 or len(vertices) != draw["vertexCount"]:
            raise ValueError("Only complete captured quads are supported")
        rect = draw.get("spriteRect")
        # Leave atlas UVs intact for fluid/generated geometry without a resolvable sprite.
        sprite = draw.get("sprite")
        if sprite and (not rect or len(rect) != 4 or rect[2] <= rect[0] or rect[3] <= rect[1]):
            raise ValueError("Sprite-local UV requires a valid sprite rectangle")
        surface = Surface(draw["layer"], draw.get("atlas"), sprite, (draw.get("tintArgb") if draw.get("tintArgb") is not None else -1) & 0xffffffff, draw.get("materialFlags") or 0, draw.get("stateEmission") or 0, draw.get("authoredQuadEmission") or 0)
        for n in range(0, len(vertices), 4):
            positions, uvs = [], []
            for v in vertices[n:n+4]:
                positions.append(tuple(v[axis] + start for axis, start in zip("xyz", origin)))
                u, w = v["u"], v["v"]
                if sprite:
                    u = (u - rect[0]) / (rect[2] - rect[0])
                    w = (w - rect[1]) / (rect[3] - rect[1])
                if not all(math.isfinite(c) for c in (*positions[-1], u, w)):
                    raise ValueError("Non-finite section geometry")
                uvs.append((u, w))
            for indexes in ((0, 1, 2), (0, 2, 3)):
                yield Triangle(tuple(positions[i] for i in indexes), tuple(uvs[i] for i in indexes), surface)

def bvh(triangles, leaf_size=8):
    if leaf_size < 1:
        raise ValueError("Leaf size must be positive")
    nodes, ordered = [], []
    bounds = []
    for tri in triangles:
        lo = tuple(min(v[axis] for v in tri.positions) for axis in range(3))
        hi = tuple(max(v[axis] for v in tri.positions) for axis in range(3))
        bounds.append((lo, hi))
    def split(indices):
        lower = tuple(min(bounds[i][0][a] for i in indices) for a in range(3))
        upper = tuple(max(bounds[i][1][a] for i in indices) for a in range(3))
        node = len(nodes)
        nodes.append(None)
        if len(indices) <= leaf_size:
            first = len(ordered)
            ordered.extend(triangles[i] for i in indices)
            nodes[node] = Node(lower, upper, -1, -1, first, len(indices))
            return node
        axis = max(range(3), key=lambda a: upper[a] - lower[a])
        indices.sort(key=lambda i: (bounds[i][0][axis] + bounds[i][1][axis], i))
        midpoint = len(indices) // 2
        left, right = split(indices[:midpoint]), split(indices[midpoint:])
        nodes[node] = Node(lower, upper, left, right, 0, 0)
        return node
    if triangles:
        split(list(range(len(triangles))))
    return nodes, ordered

def write_scene(paths, output):
    triangles = [t for p in paths for t in section_triangles(json.loads(p.read_text(encoding="utf-8")))]
    nodes, triangles = bvh(triangles)
    surface_ids = {}
    with output.open("xb") as stream:
        stream.write(struct.pack("<4sIII", b"PBM1", len(nodes), len(triangles), 0))
        for n in nodes:
            stream.write(struct.pack("<6f4i", *n.lower, *n.upper, n.left, n.right, n.first, n.count))
        for t in triangles:
            sid = surface_ids.setdefault(t.surface, len(surface_ids))
            stream.write(struct.pack("<15fI", *(v for p in t.positions for v in p), *(u for v in t.uv for u in v), sid))
        stream.seek(12)
        stream.write(struct.pack("<I", len(surface_ids)))
    return surface_ids

if __name__ == "__main__":
    import argparse
    from dataclasses import asdict
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("--output", required=True, type=Path)
    args.add_argument("captures", nargs="+", type=Path)
    cfg = args.parse_args()
    surface_ids = write_scene(cfg.captures, cfg.output)
    with cfg.output.with_suffix(".materials.json").open("x", encoding="utf-8") as sidecar:
        json.dump([asdict(s) for s in surface_ids], sidecar, ensure_ascii=False, indent=2)
        sidecar.write("\n")
