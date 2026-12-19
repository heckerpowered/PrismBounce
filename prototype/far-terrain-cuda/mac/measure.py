"""Compare independently generated column masks in a level 4K perspective camera."""
import argparse
import json
import math
from pathlib import Path
import subprocess
import tempfile

import numpy as np
from scipy.spatial import cKDTree


SPAN = 1024
ORIGINS = {"a": (0, 100352), "b": (-1024, -1024)}
DEPTHS = (8000, 16000, 32000, 64000, 100000, 200000)
YAWS = (0, 37, 90, 143, 180, 217, 270, 323)
EYE_Y = 96
FOCAL = 1080 / math.tan(math.radians(35))


def sampling_pitch(depth, x, z):
    tangent = math.tan(math.radians(35))
    scale = FOCAL * math.sqrt(2 * (1 + tangent**2 + (tangent * 3840 / 2160)**2))
    pitch = 1
    while (pitch * 2 <= SPAN and scale * pitch * 2 <= depth
           and all(i % (pitch * 2) == 0 for i in (x, z, SPAN))):
        pitch *= 2
    return pitch


def load_mask(path, pitch):
    return np.memmap(path, np.uint8, "r", shape=(SPAN // pitch, SPAN // pitch, 48))


def top_heights(mask):
    bit_height = np.array([v.bit_length() for v in range(256)], dtype=np.int16)
    top = np.full(mask.shape[:2], -64, dtype=np.int16)
    for band in range(48):
        bits = mask[:, :, band]
        top = np.where(bits != 0, -64 + band * 8 + bit_height[bits], top)
    return top


def project(exe, mask, span, pitch, depth, yaw, sub, path, sky_only=False):
    subprocess.run([str(exe), str(mask), *map(str, (span, pitch, depth, yaw, EYE_Y, sub)), str(path),
                    *(["skyline"] if sky_only else [])], check=True)
    with path.open("rb") as file:
        left, bottom, width, height = np.fromfile(file, "<i4", 4).tolist()
        skyline = np.fromfile(file, "<f8", width)
        coverage = np.fromfile(file, "u1").reshape(width, height).view(bool)
    return (left, bottom), skyline, coverage


def boundary(mask):
    # One subsample of empty padding surrounds the physical object in both renders.
    center = mask[1:-1, 1:-1]
    interior = mask[:-2, 1:-1] & mask[2:, 1:-1] & mask[1:-1, :-2] & mask[1:-1, 2:]
    return np.argwhere(center & ~interior) + 1


def boundary_distance(a, b, sub):
    ea, eb = boundary(a), boundary(b)
    if not len(ea) or not len(eb):
        raise ValueError("empty render")
    ab, bi = cKDTree(eb).query(ea)
    ba, ai = cKDTree(ea).query(eb)
    if ab.max() >= ba.max():
        i = ab.argmax()
        witness = [ea[i], eb[bi[i]]]
    else:
        i = ba.argmax()
        witness = [ea[ai[i]], eb[i]]
    return max(ab.max(), ba.max()) / sub, np.array(witness)


def compare(exe, directory, region, depth, yaw, sub, temp, span=SPAN, ref=None, proxy=None):
    x0, z0 = ORIGINS[region]
    pitch = sampling_pitch(depth, x0, z0)
    ref = ref or directory / f"ref-{region}.mask"
    proxy = proxy or directory / f"{region}-{pitch}.mask"
    origin, sr, a = project(exe, ref, span, 1, depth, yaw, sub, temp / "ref")
    origin_b, sp, b = project(exe, proxy, span, pitch, depth, yaw, sub, temp / "proxy")
    if origin != origin_b or a.shape != b.shape or not np.array_equal(np.isfinite(sr), np.isfinite(sp)):
        raise ValueError("projection footprint mismatch")
    active = np.isfinite(sr)
    delta = abs(sr[active] - sp[active])
    edge_max, witness = boundary_distance(a, b, sub)
    coverage = lambda m: m.reshape(m.shape[0]//sub, sub, m.shape[1]//sub, sub).mean(axis=(1, 3))
    pixels = abs(coverage(a) - coverage(b))
    yaw_r = math.radians(yaw)
    center_depth = depth + .5 * span * (abs(math.sin(yaw_r)) + abs(math.cos(yaw_r)))
    result = dict(region=region, depth=depth, yaw=yaw, pitch=pitch, sub=sub, span=span,
                  camera_xyz=[x0 + span/2 - center_depth*math.sin(yaw_r), EYE_Y,
                              z0 + span/2 - center_depth*math.cos(yaw_r)],
                  sky_rays=int(active.sum()), sky_p95_px=float(np.percentile(delta, 95)),
                  sky_max_px=float(delta.max()), sky_over_1_rays=int(np.count_nonzero(delta >= 1)),
                  boundary_hausdorff_px=float(edge_max), worst_pixel_coverage_delta=float(pixels.max()),
                  witness_ref_proxy_px=((witness+.5)/sub+origin).tolist())
    rays = np.flatnonzero(active)
    trim = len(rays) // 10
    inner = rays[trim:len(rays)-trim]
    inner_index = int(inner[np.argmax(abs(sr[inner] - sp[inner]))])
    result["central80_sky_max_px"] = float(abs(sr[inner_index] - sp[inner_index]))
    result["central80_worst_sky_xy_px"] = [origin[0] + (inner_index + .5) / sub, float(sr[inner_index]), float(sp[inner_index])]
    index = int(np.nanargmax(abs(sr - sp)))
    result["worst_sky_xy_px"] = [origin[0] + (index + .5) / sub, float(sr[index]), float(sp[index])]
    return result, (origin, sr, sp, a, b)


def dense_skyline(exe, directory, row, sub, temp):
    region, depth, yaw, pitch = (row[k] for k in ("region", "depth", "yaw", "pitch"))
    origin, sr, _ = project(exe, directory/f"ref-{region}.mask", SPAN, 1, depth, yaw, sub, temp/"sky-ref", True)
    _, sp, _ = project(exe, directory/f"{region}-{pitch}.mask", SPAN, pitch, depth, yaw, sub, temp/"sky-proxy", True)
    active = np.isfinite(sr)
    if not np.array_equal(active, np.isfinite(sp)):
        raise ValueError("projection footprint mismatch")
    rays = np.flatnonzero(active)
    trim = len(rays) // 10
    inner = rays[trim:len(rays)-trim]
    delta = abs(sr - sp)
    maximum = int(rays[np.argmax(delta[rays])])
    central = int(inner[np.argmax(delta[inner])])
    def position(i):
        return [origin[0] + (i + .5) / sub, float(sr[i]), float(sp[i])]
    return dict(sub=sub, sky_rays=len(rays), sky_max_px=float(delta[maximum]),
                sky_p95_px=float(np.percentile(delta[rays], 95)), sky_over_1_rays=int(np.sum(delta[rays] >= 1)),
                central80_sky_max_px=float(delta[central]), worst_sky_xy_px=position(maximum),
                central80_worst_sky_xy_px=position(central))


def top_visible(mask, pitch, camera_xyz, target_xyz):
    # Trace the open segment to the top-face center inside this isolated tile.
    eye, target = np.asarray(camera_xyz), np.asarray(target_xyz)
    direction = target - eye
    planes = np.arange(0, SPAN+1, pitch)
    cuts = [np.array([0., 1.])]
    for axis in (0, 2):
        if direction[axis] != 0:
            t = (planes-eye[axis])/direction[axis]
            cuts.append(t[(t > 0) & (t < 1)])
    t = np.unique(np.concatenate(cuts))
    points = eye + t[:,None]*direction
    mids = (points[:-1] + points[1:])*.5
    for i in np.flatnonzero((mids[:,0] >= 0) & (mids[:,0] < SPAN) & (mids[:,2] >= 0) & (mids[:,2] < SPAN)):
        low, high = sorted((points[i,1], points[i+1,1]))
        first = max(0, math.floor(low)+64)
        after = min(384, (math.ceil(high) if high > low else math.floor(high)+1)+64)
        if after > first:
            bits = int.from_bytes(mask[int(mids[i,2]/pitch), int(mids[i,0]/pitch)].tobytes(), "little")
            if (bits >> first) & ((1 << (after-first))-1):
                return False
    return True


def add_surface_projections(results, directory):
    # Compare top faces at the same horizontal point. Perspective depth is the
    # same for the pair in a level camera; this metric includes occluded points.
    pos = np.arange(SPAN) + .5 - SPAN/2
    for region, (x0,z0) in ORIGINS.items():
        ref_mask = load_mask(directory / f"ref-{region}.mask", 1)
        ref = top_heights(ref_mask)
        rows = [r for r in results["views"] if r["region"] == region]
        for pitch in sorted({r["pitch"] for r in rows}):
            proxy_mask = load_mask(directory / f"{region}-{pitch}.mask", pitch)
            coarse = top_heights(proxy_mask)
            proxy = coarse.repeat(pitch, axis=0).repeat(pitch, axis=1)
            height_error = abs(ref - proxy)
            for row in (r for r in rows if r["pitch"] == pitch):
                yaw = math.radians(row["yaw"])
                fx, fz = math.sin(yaw), math.cos(yaw)
                depth = row["depth"] + SPAN/2 * (abs(fx)+abs(fz)) + pos[None,:]*fx + pos[:,None]*fz
                error = height_error * FOCAL / depth
                z,x = np.unravel_index(error.argmax(), error.shape)
                camera = np.asarray(row["camera_xyz"]) - [x0,0,z0]
                def visible(mask, step, top):
                    return top_visible(mask, step, camera, [x+.5, float(top[z,x]), z+.5])
                row["corresponding_top_including_occluded"] = dict(
                    max_px=float(error[z,x]), p99_px=float(np.percentile(error, 99)),
                    columns_at_least_1px=int(np.count_nonzero(error >= 1)),
                    world_xz=[int(x+x0),int(z+z0)], ref_top_y=int(ref[z,x]), proxy_top_y=int(proxy[z,x]),
                    witness_ref_visible=visible(ref_mask, 1, ref), witness_proxy_visible=visible(proxy_mask, pitch, proxy))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project", type=Path)
    parser.add_argument("masks", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--device", default="unrecorded OpenCL GPU")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    rows, sites = [], {}
    with tempfile.TemporaryDirectory() as scratch:
        temp = Path(scratch)
        for region in ORIGINS:
            native = load_mask(args.masks / f"ref-{region}.mask", 1)
            top = top_heights(native)
            sites[region] = dict(origin=ORIGINS[region], reference_top_y=[int(top.min()), int(top.max())], lod={})
            for pitch in (1, 2, 4, 8, 16, 32):
                proxy_file = args.masks / f"{region}-{pitch}.mask"
                gpu = load_mask(proxy_file, pitch)
                sampled = native[pitch//2::pitch, pitch//2::pitch]
                different_bits = int(np.bitwise_count(gpu ^ sampled).sum())
                sites[region]["lod"][pitch] = dict(columns=gpu.shape[0]**2, bytes=proxy_file.stat().st_size,
                                                    mismatched_sampled_block_bits=different_bits)
            for depth in DEPTHS:
                for yaw in YAWS:
                    row, _ = compare(args.project.resolve(), args.masks, region, depth, yaw, 64, temp)
                    row["fine_skyline"] = dense_skyline(args.project.resolve(), args.masks, row, 512, temp)
                    rows.append(row)
                print(region, depth, max(r["sky_max_px"] for r in rows[-len(YAWS):]),
                      max(r["boundary_hausdorff_px"] for r in rows[-len(YAWS):]), flush=True)
        # Explicit near control, where a single block at the near edge exceeds one pixel.
        # Use the NW 128x128 crop from the independently generated pitch-one masks.
        for name, path in [("near-ref", "ref-b.mask"), ("near-proxy", "b-1.mask")]:
            load_mask(args.masks/path, 1)[:128, :128].tofile(temp/name)
        near, _ = compare(args.project.resolve(), args.masks, "b", 1000, 37, 8, temp, 128,
                          temp/"near-ref", temp/"near-proxy")
        refined = []
        for metric in ("sky_max_px", "central80_sky_max_px", "boundary_hausdorff_px", "worst_pixel_coverage_delta"):
            worst = max(rows, key=lambda r: r[metric])
            if any((r["region"],r["depth"],r["yaw"]) == (worst["region"],worst["depth"],worst["yaw"]) for r in refined):
                continue
            row, _ = compare(args.project.resolve(), args.masks, worst["region"], worst["depth"], worst["yaw"], 128, temp)
            refined.append(row)
    results = dict(minecraft="26.3", device=args.device, seed=123456789,
                   frame=[3840,2160], vertical_fov_degrees=70, eye_y=EYE_Y,
                   measurement="isolated final_density>0 solid including cut faces, empty sky, no shading",
                   sites=sites, near_control=near, views=rows, refined_worst_views=refined)
    add_surface_projections(results, args.masks)
    (args.output/"measurements.json").write_text(json.dumps(results, indent=2) + "\n")


if __name__ == "__main__":
    main()
