"""Compare pixel-center CPU/GPU hits and check the section-aligned square from --owned-radius."""
import argparse
import json
import math
from pathlib import Path
import numpy as np


def load_probe(path, height, width):
    data = np.fromfile(path, dtype="<f4").reshape(height, width, 4)
    if not np.isfinite(data).all() or (data[..., 0] < 0).any():
        raise ValueError(f"Invalid distance or nonfinite probe channel in {path}")
    return data


def in_owned_sections(t, code, hit, eye, rays, low, high, tolerance):
    point = eye + rays * np.where(hit, t, 0)[..., None]
    uncertain = np.zeros(hit.shape, dtype=bool)
    near_box = np.all((point >= low-tolerance) & (point <= high+tolerance), axis=2)
    for axis, weight in enumerate((1, 3, 9)):
        coordinates = point[..., axis]
        face_axis = abs(code) == weight
        # A cube face on a boundary owns the inward block. A tangential near-tie
        # (including a crossed plant plane) cannot be settled from quantized t alone.
        for edge in (low[axis], high[axis]):
            near = abs(coordinates-edge) <= tolerance
            uncertain |= hit & near_box & near & ~face_axis
            coordinates[near & face_axis] = edge
        coordinates -= np.where(face_axis, np.sign(code) * tolerance, 0.)
    block = np.floor(point)
    return hit & np.all((block >= low) & (block < high), axis=2), uncertain


def compare(t, state, normal, hit, gpu_t, gpu_state, gpu_normal, gpu_hit):
    joint = hit & gpu_hit
    error = abs(t[joint].astype(float) - gpu_t[joint])
    n = np.count_nonzero
    return dict(cpu_hits=int(n(hit)), gpu_hits=int(n(gpu_hit)),
                both_hit=int(n(joint)), both_miss=int(n(~hit & ~gpu_hit)),
                cpu_only_hit=int(n(hit & ~gpu_hit)), gpu_only_hit=int(n(gpu_hit & ~hit)),
                state_mismatches_on_both=int(n(joint & (state != gpu_state))),
                normal_mismatches_on_both=int(n(joint & ~np.isclose(normal, gpu_normal, atol=1e-5, rtol=0))),
                absolute_t_error_blocks=dict(p99=float(np.percentile(error, 99)) if error.size else None,
                                             max=float(error.max()) if error.size else None))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("reference", "probe", "owned", "camera"):
        parser.add_argument(name, type=Path)
    parser.add_argument("--owned-radius", type=int, default=96, help="blocks, rounded outwards to full section columns")
    parser.add_argument("--boundary-tolerance", type=float, default=.001,
                        help="world-space reconstruction tolerance for tangential hits (blocks)")
    args = parser.parse_args()
    if not 0 < args.boundary_tolerance < .5:
        parser.error("--boundary-tolerance must be positive and less than half a block")
    if args.owned_radius <= 0:
        parser.error("--owned-radius must be positive")
    cam = json.loads(args.camera.read_text())
    w, h = cam["width"], cam["height"]
    plain, owned = (load_probe(p, h, w) for p in (args.probe, args.owned))
    with np.load(args.reference) as ref:
        t, state = ref["t"], ref["state"]
        normal_code = ref["normal"] @ np.array([1., 3., 9.])
    if t.shape != (h, w) or state.shape != t.shape or normal_code.shape != t.shape:
        raise ValueError("Camera and reference dimensions disagree")
    cpu_hit, gpu_hit = np.isfinite(t), plain[..., 3] != 0
    eye = np.array(cam["eye"], dtype=float)
    scale = math.tan(math.radians(cam["verticalFov"]) / 2) / h
    y, x = np.ogrid[:h, :w]
    rays = (np.array(cam["forward"]) + np.array(cam["right"]) * ((2*x+1-w)*scale)[..., None]
            + np.array(cam["up"]) * ((h-2*y-1)*scale)[..., None])
    rays /= np.linalg.norm(rays, axis=2, keepdims=True)
    low = np.floor((eye-args.owned_radius)/16)*16
    high = np.ceil((eye+args.owned_radius)/16)*16
    low[1], high[1] = -64, 320
    # When reading an original render_far.py capture, verify the claimed ownership mask itself.
    mask_path, camera_bin = args.owned.with_name("ownership.u32"), args.owned.with_name("camera.bin")
    verified_mask = mask_path.is_file() and camera_bin.is_file()
    if verified_mask:
        words = np.fromfile(mask_path, dtype="<u4")
        local_eye = np.fromfile(camera_bin, dtype="<f4", count=3, offset=64)
        base = np.rint(eye[[0,2]]-local_eye[[0,2]]).astype(int)
        origin = low[[0,2]].astype(int)-base
        cells = ((high-low)[[0,2]]/16).astype(int)
        if (not np.array_equal(words[:4].view("<i4"), [*origin,*cells]) or
                words.size != 4 + np.prod(cells) or np.any(words[4:] != 0xffffff)):
            raise ValueError("Owned capture mask differs from --owned-radius or has partial-height columns")
    second = owned[..., 3] != 0
    domain = eye, rays, low, high, args.boundary_tolerance
    inside, _ = in_owned_sections(plain[..., 0], plain[..., 2], gpu_hit, *domain)
    remaining, near_boundary = in_owned_sections(owned[..., 0], owned[..., 2], second, *domain)
    cpu_owned, cpu_boundary = in_owned_sections(t, normal_code, cpu_hit, *domain)
    merged = cpu_owned | second
    merged_t = np.where(cpu_owned, t, owned[..., 0])
    merged_state = np.where(cpu_owned, state, owned[..., 1])
    merged_normal = np.where(cpu_owned, normal_code, owned[..., 2])
    n = np.count_nonzero
    result = dict(camera=cam, pixels=w*h,
        unowned_probe_vs_reference=compare(t,state,normal_code,cpu_hit,plain[...,0],plain[...,1],plain[...,2],gpu_hit),
        owned_box_half_open=[low.astype(int).tolist(), high.astype(int).tolist()],
        capture_mask_verified=verified_mask, boundary_tolerance_blocks=args.boundary_tolerance,
        original_hits_inside=int(n(inside)),
        owned_pass_hits=int(n(second)), nominal_owned_pass_hits_inside=int(n(remaining)),
        owned_pass_hits_inside_away_from_edge=int(n(remaining & ~near_boundary)),
        nominal_inside_edge_pixels_xy=np.argwhere(remaining & near_boundary)[:,::-1].tolist(),
        outside_hits_near_box_edge=int(n(~remaining & near_boundary)),
        previously_inside_now_miss=int(n(inside & ~second)),
        previously_inside_now_farther=int(n(inside & second & (owned[..., 0] > plain[..., 0]))),
        changed_probes_outside_initial_owned_hits=int(n(~inside & ~np.all(plain == owned, axis=2))),
        cpu_first_hit_assigned_to_vanilla=int(n(cpu_owned)), cpu_hits_near_box_edge=int(n(cpu_boundary)),
        ambiguous_cpu_assignments_changing_composed_hit_miss=int(n(cpu_boundary & (cpu_hit != second))),
        composed_vs_reference=compare(t,state,normal_code,cpu_hit,merged_t,merged_state,merged_normal,merged))
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
