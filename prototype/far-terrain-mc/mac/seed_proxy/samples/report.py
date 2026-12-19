"""Summarize the fixed-camera far experiment without treating its source as vanilla."""
import argparse
import csv
import json
from pathlib import Path

import numpy as np


def tag(phase):
    return 'canonical' if phase == 0 else f'canonical-s{phase-1}'


def rows(path):
    with path.open(newline='') as stream:
        return list(csv.DictReader(stream))


def paired_draws(folder, samples):
    pairs = []
    for index, row in enumerate(samples):
        name = tag(index) + '-draws.csv' if index else 'draws.csv'
        file = folder / name
        if not file.exists():
            if float(row['source_ms']) or float(row['proxy_ms']):
                raise ValueError(f'Missing timing data in {file}')
            continue
        data = rows(file)
        for pair, values in enumerate(data):
            if int(values['pair']) != pair:
                raise ValueError(f'Missing draw pair in {file}')
            pairs.append([float(values['source_ms']), float(values['proxy_ms'])])
    if not pairs:
        return None
    times = np.asarray(pairs)
    if not np.isfinite(times).all() or np.any(times <= 0):
        raise ValueError('Invalid draw duration')
    means = times.mean(axis=0)
    # Match the nearest-rank P95 in select.cpp. Do not average per-phase P95s.
    tail = np.sort(times, axis=0)[int(np.ceil(len(pairs) * .95)) - 1]
    measured = [s for s in samples if float(s['source_ms']) > 0]
    return dict(pairs=len(pairs), measured_phases=len(measured), source_mean_ms=means[0], compact_mean_ms=means[1],
                source_p95_ms=tail[0], compact_p95_ms=tail[1], compact_slower_pairs=int(np.sum(times[:, 1] >= times[:, 0])),
                selections=[s['selection'] for s in measured], break_even_frames=[int(s['break_even_frames']) for s in measured],
                planned_frames=[int(s['planned_frames']) for s in measured], chosen_mean_including_discovery_ms=np.mean([float(s['active_ms']) for s in measured]))


def counts(samples, proof):
    limits = {}
    if proof:
        limits = {r['phase']: int(r['lower_total']) for r in rows(proof)}
    out = []
    for row in samples:
        phase = row['phase']
        full = int(row['source_opaque']) + int(row['source_water'])
        reduced = int(row['compact_opaque']) + int(row['compact_water'])
        record = dict(phase=int(phase), source=full, compact=reduced, retained_vanilla_water=int(row['live_water']))
        if proof:
            lower = limits[phase]
            if lower > reduced:
                raise ValueError('Deletion bound exceeds measured selection, check the source, order and coverage assumptions')
            record.update(deletion_bound=lower, gap=reduced - lower)
        out.append(record)
    return out


def read_frame(folder, stem, label, size):
    path = folder / f'{stem}-{label}'
    for ext in ('rgba', 'f32'):
        data = np.fromfile(path.with_suffix('.' + ext), '<u4')
        if data.size != size:
            raise ValueError(f'Unexpected {ext} readback size for {path}')
        yield data


def read_live(folder, name, size):
    pixels = np.fromfile(folder / name, '<u4')
    if pixels.size != size:
        raise ValueError(f'Unexpected foreground readback size for {name}')
    return pixels


def comparison(folder, capture, phases, size, stage, prefix=None, same_live=None):
    totals = np.zeros(7, dtype=np.int64)
    records = {}
    if prefix is not None:
        records = {name: np.zeros(5, dtype=np.int64) for name in ('unchanged_hit', 'changed_hit', 'new_hit', 'lost_hit', 'both_empty')}
    stable = {k: np.zeros_like(v) for k, v in records.items()}
    for phase in range(phases):
        stem = tag(phase) + '-' + stage
        color, depth = read_frame(capture, stem, 'original', size)
        selected, z = read_frame(folder, stem, 'proxy', size)
        c, d = color != selected, depth != z
        occupied = depth != 0
        if prefix is not None:
            prev, prev_depth = read_frame(prefix, stem, 'original', size)
            before = prev_depth != 0
            unchanged = (prev == color) & (prev_depth == depth)
            masks = (occupied & unchanged, occupied & before & ~unchanged, occupied & ~before, ~occupied & before, ~occupied & ~before)
            for name, mask in zip(records, masks):
                subsets = [(records[name], mask)]
                if same_live is not None:
                    subsets.append((stable[name], mask & same_live[phase]))
                for counts, subset in subsets:
                    counts += [np.sum(subset), np.sum(c & subset), np.sum(d & subset), np.sum((c | d) & subset), np.sum((z != 0) & subset)]
        totals += [np.sum(c), np.sum(d), np.sum(c | d), np.sum(c & occupied), np.sum(d & occupied),
                   np.sum(occupied & (z == 0)), np.sum(~occupied & (z != 0))]
    keys = ('rgba8', 'd32', 'either', 'rgba8_at_reference_hits', 'd32_at_reference_hits', 'lost_hits', 'added_hits')
    result = dict(zip(keys, totals.tolist()))
    if records:
        fields = ('samples', 'rgba8', 'd32', 'either', 'candidate_hits')
        result['by_reference_change'] = {k: dict(zip(fields, v.tolist())) for k, v in records.items()}
        if same_live is not None:
            result['by_change_at_identical_foreground'] = {k: dict(zip(fields, v.tolist())) for k, v in stable.items()}
    return result


def reference_camera(reference, spec, generation, radius):
    camera = json.loads((reference / 'canonical-camera.json').read_text())
    eye = spec[32:35].view('<f4').astype(float) - spec[36:39].view('<f4')
    matrix = spec[:32].view('<f4')
    if not np.allclose(eye, camera['eye'], atol=1e-6, rtol=0) or not np.array_equal(matrix, np.asarray(camera['rotation'] + camera['projection'], '<f4')):
        raise ValueError('Different reference viewpoint')
    if camera['seed'] != generation['seed'] or (camera['width'], camera['height']) != tuple(spec[40:42]):
        raise ValueError('Different reference seed or dimensions')
    if not radius or radius <= 0 or not np.isfinite(radius):
        raise ValueError('Supply the actual radius of each independent reference')


def repeated_sources(folder, phases):
    """Reject incomplete replays, including a truncated tail on a whole-phase boundary."""
    data = rows(folder / 'repeats.csv')
    runs = int(data[0]['runs']) if data else 0
    if runs < 2 or len(data) != phases * (runs - 1):
        raise ValueError('Incomplete source repetitions')
    for i, row in enumerate(data):
        phase, index = divmod(i, runs - 1)
        if (int(row['phase']), int(row['run']), int(row['runs'])) != (phase, index + 2, runs):
            raise ValueError('Inconsistent source repetition order')
    fields = ('opaque_rgba8', 'opaque_d32', 'composite_rgba8', 'composite_d32')
    def totals(prefix):
        return {key: sum(int(row[prefix + key]) for row in data) for key in fields}
    return dict(runs_per_phase=runs, retries_vs_reference=totals(''), retries_vs_first=totals('drift_'))


def report(scene, folder, proof, reference, reference_radius, prefix=None, prefix_radius=None):
    generation = json.loads((scene / 'result.json').read_text())
    source_only = (folder / 'source.csv').exists()
    if source_only and (proof is not None or reference is None):
        raise ValueError('A source readback needs an independent reference and has no compression bound')
    samples = rows(folder / ('source.csv' if source_only else 'samples.csv'))
    if not samples or len(samples) > 17 or [int(s['phase']) for s in samples] != list(range(len(samples))):
        raise ValueError('Incomplete sample sequence')
    spec = np.fromfile(scene / 'projection.bin', '<u4')
    width, height, count = map(int, spec[40:43])
    if count < len(samples):
        raise ValueError('More phases than the projection supports')
    result = dict(generation=generation, samples_per_layer=width * height * len(samples), phases=len(samples),
                  readback='source' if source_only else 'selected')
    if not source_only:
        result['compact_vs_source'] = {field: sum(int(row[field]) for row in samples) for field in ('front_color', 'front_depth', 'final_color', 'final_depth')}
        result['triangles_excluding_live'] = counts(samples, proof)
        result['paired_draws'] = paired_draws(folder, samples)
    if reference is not None:
        reference_camera(reference, spec, generation, reference_radius)
        same_live, differing = [], []
        if prefix is not None:
            reference_camera(prefix, spec, generation, prefix_radius)
            if prefix_radius >= reference_radius:
                raise ValueError('The prefix must have smaller radius than the reference')
            # Disallow treating an unrelated subpixel shift as a distance effect.
            # Changing the generation domain can still change *old* hits.
            for i in range(len(samples)):
                for kind in ('02', '03'):
                    name = tag(i) + '-_uniform_00_' + kind + '.bin'
                    if (reference / name).read_bytes()[:64] != (prefix / name).read_bytes()[:64]:
                        raise ValueError(f'Different reference transform in {name}')
                identical = np.ones(width * height, dtype=bool)
                for kind in ('background', 'foreground'):
                    name = f'{tag(i)}-{kind}-0-{width}-{height}'
                    same = read_live(reference, name, width * height) == read_live(prefix, name, width * height)
                    identical &= same
                    if not same.all():
                        differing.append(name)
                same_live.append(identical)
        end = generation.get('outer_domain', {}).get('end_blocks', generation['radius_blocks'])
        opaque = comparison(folder, reference, len(samples), width * height, 'OPAQUE', prefix, same_live)
        composite = comparison(folder, reference, len(samples), width * height, 'TRANSLUCENT', prefix, same_live)
        # A larger radius may add legitimate samples over empty sky. A
        # zero overlap error alone never certifies the missing reference.
        complete = len(samples) == count == 17 and reference_radius == end
        exact = complete and not (opaque['either'] or composite['either'])
        if source_only and (folder / 'repeats.csv').exists():
            replay = repeated_sources(folder, len(samples))
            result['repetitions'] = replay
            exact = exact and not any(replay['retries_vs_reference'].values()) and not any(replay['retries_vs_first'].values())
        result['vanilla'] = dict(reference_radius_blocks=reference_radius, candidate_radius_blocks=end, equal_radius=reference_radius == end,
                                 opaque=opaque, composite=composite, same_radius_all_phases_exact=exact)
        if prefix is not None:
            result['vanilla']['prefix_radius_blocks'] = prefix_radius
            result['vanilla']['changed_foreground_planes'] = differing
            result['vanilla']['changed_foreground_samples'] = sum(int((~mask).sum()) for mask in same_live)
    elif prefix is not None or reference_radius is not None:
        raise ValueError('Supply --vanilla for comparisons')
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('scene', type=Path, help='cold run_region.py output')
    parser.add_argument('selection', type=Path, help='select output with saved readbacks')
    parser.add_argument('--bound', type=Path, help='bound CSV for the same scene')
    parser.add_argument('--vanilla', type=Path, help='independent vanilla raw capture')
    parser.add_argument('--reference-radius', type=float, help='horizontal extent of the reference in blocks')
    parser.add_argument('--prefix', type=Path, help='optional smaller independent capture to isolate newly covered samples')
    parser.add_argument('--prefix-radius', type=float, help='horizontal extent of that capture in blocks')
    args = parser.parse_args()
    print(json.dumps(report(args.scene, args.selection, args.bound, args.vanilla, args.reference_radius, args.prefix, args.prefix_radius), indent=2, allow_nan=False))
