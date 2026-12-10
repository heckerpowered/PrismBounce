"""Summarize a fixed-camera Prism ultra-far CSV. Uses only the Python standard library."""
import argparse
import csv
import math
import statistics
from collections import defaultdict
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("csv", type=Path, help="ultrafar-*.csv from the Minecraft instance")
args = parser.parse_args()
views = defaultdict(lambda: defaultdict(list))
with args.csv.open(encoding="utf-8", newline="") as stream:
    for row in csv.DictReader(stream):
        if row["measured"] != "true" or not math.isfinite(float(row["frame_interval_ms"])):
            continue
        if row["mode"] != "off" and row["drawn"] != "true":
            continue
        views[row["width"], row["height"], row["view"]][row["mode"]].append(row)

def metric(rows, field):
    values = sorted(float(row[field]) for row in rows if row[field] and math.isfinite(float(row[field])))
    if not values:
        return "n/a"
    p95 = values[math.ceil(len(values) * 0.95) - 1]
    return f"{statistics.median(values):.4f}/{p95:.4f} (n={len(values)})"

print("Median/p95 in ms, grouped by exact view and resolution")
found = False
for (width, height, view), modes in views.items():
    if max(map(len, modes.values())) < 60:
        continue
    found = True
    print(f"\n{width}x{height} view={view}")
    for mode in ("off", "flat", "hierarchy"):
        if mode in modes:
            rows = modes[mode]
            print(f"  {mode:9} frame {metric(rows,'frame_interval_ms')}  "
                  f"submit {metric(rows,'submit_cpu_ms')}  GPU {metric(rows,'far_pass_gpu_ms')}")
    if len(modes) < 3:
        print("  Incomplete comparison at this camera. Keep the camera fixed for a full cycle.")
if not found:
    print("No stable visible view with 60 measured frames. Check the seed, camera and latest.log.")
