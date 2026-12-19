"""Add 256-block terrain tiles where a development survey exceeds a pixel-error threshold."""
import argparse
import json
from pathlib import Path

import numpy as np


def extend_tiles(existing, surveys, threshold):
    tiles = list(existing)
    known = {(x, z) for x, z, *_ in tiles}
    counts = {}
    for filename in surveys:
        with np.load(filename, allow_pickle=False) as survey:
            columns, errors = survey["reference"], survey["delta_px"]
            if errors.shape != (len(columns),) or not np.isfinite(errors).all():
                raise ValueError(f"Invalid column errors in {filename}")
            coords = np.floor(columns[errors >= threshold, :2] / 256).astype(int)
            for (x, z), count in zip(*np.unique(coords, axis=0, return_counts=True)):
                key = (int(x), int(z))
                counts[key] = counts.get(key, 0) + int(count)
    tiles.extend([x, z, count] for (x, z), count in counts.items() if (x, z) not in known)
    return tiles


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("existing", type=Path, help="Arrays of tile X, tile Z and selection weight")
    parser.add_argument("output", type=Path)
    parser.add_argument("surveys", nargs="+", type=Path, help="Development columns and their screen-space errors")
    parser.add_argument("--threshold", type=float, default=1.0, help="Euclidean displacement in framebuffer pixels")
    args = parser.parse_args()
    if not np.isfinite(args.threshold) or args.threshold <= 0:
        parser.error("threshold must be finite and positive")
    tiles = extend_tiles(json.loads(args.existing.read_text()), args.surveys, args.threshold)
    args.output.write_text(json.dumps(tiles))
