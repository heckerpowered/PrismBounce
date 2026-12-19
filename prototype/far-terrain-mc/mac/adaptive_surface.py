"""Continuous polar height-field patches for a fixed Minecraft camera."""
import numpy as np

COLUMN = np.dtype([("top", ">i2"), ("biome", "u1"), ("wet", "u1"), ("tint", ">u4")])
BIAS = 1 << 26


def column_keys(x, z):
    return ((np.floor(x).astype("i8") + BIAS) << 27) | (np.floor(z).astype("i8") + BIAS)


def world_xz(eye, radii, angles, rows, columns, u, v):
    radius = radii[rows] + (radii[rows + 1] - radii[rows]) * v
    a, b = angles[columns], angles[columns + 1]
    x = eye[0] + radius * (np.sin(a) + (np.sin(b) - np.sin(a)) * u)
    z = eye[2] + radius * (np.cos(a) + (np.cos(b) - np.cos(a)) * u)
    return x, z


def surface_attributes(top, biome, grass, wet, canopy, biome_sprite):
    material = np.where(wet, 6, biome_sprite[biome])
    height = top.astype(float) + 1 + np.where(wet, 0, canopy[biome])
    rgb = np.full(material.shape, 0xffffff, dtype="u4")
    for code, tint in [(1, 0x65a14e), (2, 0x619961), (6, 0x3f76e4)]:
        rgb[material == code] = tint
    rgb[material == 0] = grass[material == 0]
    return height, material, 0xff000000 | ((rgb & 255) << 16) | (rgb & 0xff00) | (rgb >> 16)


class AdaptiveSurface:
    """Sample the two triangles per subcell including the shared edges of neighboring cells."""

    def __init__(self, survey, levels, keys, detail, eye, biome_surfaces):
        self.r, self.a = survey["r"], survey["az"]
        self.levels, self.keys, self.detail = levels, keys, detail
        self.eye = np.asarray(eye)
        self.canopy, self.biome_sprite = biome_surfaces(survey["biome_names"])
        top, biome, grass = survey["top"], survey["biome"].copy(), survey["grass"].copy()
        if levels.shape != (len(self.r) - 1, len(self.a) - 1) or len(keys) != len(detail):
            raise ValueError("Surface grid and seed query data disagree")
        wet = np.zeros(top.shape, bool)
        rows, cols = np.where(top < 63)
        x = self.eye[0] + self.r[rows] * np.sin(self.a[cols])
        z = self.eye[2] + self.r[rows] * np.cos(self.a[cols])
        state = self.columns(x, z)
        if not np.array_equal(state["top"], top[rows, cols]):
            raise ValueError("Seed columns disagree at shared surface vertices")
        wet[rows, cols] = state["wet"] != 0
        biome[rows, cols], grass[rows, cols] = state["biome"], state["tint"]
        self.y, self.material, self.colour = surface_attributes(top, biome, grass, wet, self.canopy, self.biome_sprite)

    def columns(self, x, z):
        keys = column_keys(x, z)
        indices = np.searchsorted(self.keys, keys)
        if np.any(indices == len(self.keys)) or not np.array_equal(self.keys[indices], keys):
            raise ValueError("Missing sampled seed column")
        return self.detail[indices]

    def cells(self, rows, cols, steps):
        shape = (len(rows), steps + 1, steps + 1)
        positions = np.empty(shape + (3,))
        material, colour = np.empty(shape, "u1"), np.empty(shape, "u4")
        for i in range(steps + 1):
            for j in range(steps + 1):
                x, z = world_xz(self.eye, self.r, self.a, rows, cols, j / steps, i / steps)
                if i % steps == 0 and j % steps == 0:
                    indices = (rows + i // steps, cols + j // steps)
                    height, sprite, tint = self.y[indices], self.material[indices], self.colour[indices]
                else:
                    detail = self.columns(x, z)
                    height, sprite, tint = surface_attributes(detail["top"], detail["biome"], detail["tint"], detail["wet"] != 0, self.canopy, self.biome_sprite)
                positions[:, i, j] = np.stack((x, height, z), axis=-1)
                material[:, i, j], colour[:, i, j] = sprite, tint
        if steps > 1:
            self._align_shared_edges(positions, rows, cols, steps)
        return positions, material[:, :-1, :-1], colour[:, :-1, :-1]

    def _align_shared_edges(self, positions, rows, cols, steps):
        edges = [
            (np.maximum(rows - 1, 0), cols, positions[:, 0]),
            (np.minimum(rows + 1, len(self.r) - 2), cols, positions[:, -1]),
            (rows, np.maximum(cols - 1, 0), positions[:, :, 0]),
            (rows, np.minimum(cols + 1, len(self.a) - 2), positions[:, :, -1]),
        ]
        for neighbor_rows, neighbor_cols, edge in edges:
            for coarse in (1, 2, 4):
                if coarse >= steps:
                    break
                selected = self.levels[neighbor_rows, neighbor_cols] == coarse
                if not selected.any():
                    continue
                stride = steps // coarse
                for index in range(1, steps):
                    if index % stride:
                        start = index // stride * stride
                        fraction = (index - start) / stride
                        edge[selected, index] = (1 - fraction) * edge[selected, start] + fraction * edge[selected, start + stride]
