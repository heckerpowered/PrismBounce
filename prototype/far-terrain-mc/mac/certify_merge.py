"""Check the exported mesh and its incremental screen-space bound using exact rationals."""
import argparse
from collections import defaultdict
from fractions import Fraction
from functools import lru_cache
import json
from math import sqrt
from pathlib import Path

import numpy as np
from merge_projected import SCALE, VERTEX, archive_digest, faces, in_band, load_view, origin


def certify(source, plan_path, result):
    if not __debug__:
        raise ValueError('Run the geometric certificate with Python assertions enabled')
    plan = json.loads(plan_path.read_text())
    decision = json.loads(result.with_suffix('.json').read_text())
    if archive_digest(source).hex()!=plan['source']:
        raise ValueError('Mismatched source')
    baseline = load_view(source)
    merged = load_view(result)
    if (baseline[:4]!=merged[:4] or len(baseline[4])!=len(merged[4])):
        raise ValueError('Different archive header or section count')
    view = baseline[3]
    rotation = np.array([Fraction(v) for v in view[8:24]],object).reshape(4,4).T
    projection = np.array([Fraction(v) for v in view[24:40]],object).reshape(4,4).T
    eye = tuple(map(Fraction,view[:3]))
    width,height = view[6:8]

    @lru_cache(maxsize=65536)
    def screen(world):
        delta = [Fraction(v)-c for v,c in zip(world,eye)]
        x,y,z = rotation[:3,:3] @ delta
        if z>=0:
            raise ValueError('Vertex behind the near plane')
        return (1-projection[0,0]*x/z)*width/2,(1+projection[1,1]*y/z)*height/2

    by_row = defaultdict(list)
    for patch_id in decision['ids']:
        patch = plan['patches'][patch_id]
        by_row[patch['row']].append(patch)
    selection = plan.get('selection','subpixel')
    if selection not in ('appearance','subpixel'):
        raise ValueError('Unknown merge selection')
    appearance = selection=='appearance'
    wide_patches = wide_savings = 0
    longest_edge_squared = Fraction(0)
    worst = 0
    before,after = np.zeros(3,int),np.zeros(3,int)
    for r,(row,target) in enumerate(zip(baseline[4],merged[4],strict=True)):
        if row[:2]!=target[:2]:
            raise ValueError('Draw order changed')
        key,layer = row[:2]
        if in_band(key,view,plan['minimum']):
            before[layer] += row[2]//3
            after[layer] += target[2]//3
        if r not in by_row:
            if row[:4]!=target[:4] or row[4].tobytes()!=target[4].tobytes() or row[5]!=target[5]:
                raise ValueError('Unlisted draw changed')
            continue
        assert in_band(key,view,plan['minimum'])
        original = faces(row)
        edited = {}
        start = origin(key)
        for patch in by_row[r]:
            ids = patch['members']
            assert len(ids)>1 and not any(i in edited for i in ids)
            replacement = np.frombuffer(bytes.fromhex(patch['vertex']),VERTEX)
            assert (layer!=2 or len(replacement)==4)
            pos = np.vstack([original[ids]['pos'].reshape(-1,3),replacement['pos']])
            assert np.any(np.ptp(pos,axis=0)==0)
            lo_x,lo_y,hi_x,hi_y = patch['bounds']
            for v in np.unique(pos,axis=0):
                # Binary32 section-local coordinates and small integer origins
                # in this capture add exactly in binary64.
                x,y = screen(tuple(float(k)+o for k,o in zip(v,start)))
                assert lo_x<=x*SCALE<=hi_x and lo_y<=y*SCALE<=hi_y
            sq = (hi_x-lo_x)**2+(hi_y-lo_y)**2
            if appearance:
                # A box diagonal can be larger than every actual triangle edge.
                # Count only replacements with an edge spanning more than one pixel.
                vertices = [screen(tuple(float(k)+o for k,o in zip(v,start))) for v in replacement['pos']]
                triangles = [(0,1,2)] if len(vertices)==3 else [(0,1,2),(2,3,0)]
                edge_squared = max(sum((vertices[a][j]-vertices[b][j])**2 for j in (0,1)) for tri in triangles for a,b in zip(tri,tri[1:]+tri[:1]))
                longest_edge_squared = max(longest_edge_squared,edge_squared)
                if edge_squared>1:
                    wide_patches += 1
                    wide_savings += len(ids)*(2 if layer==2 else 1)-len(triangles)
            else:
                assert sq<SCALE*SCALE
            worst = max(worst,sq)
            for i in ids:
                edited[i] = []
            edited[ids[0]] = [replacement] if layer==2 or len(replacement)==3 else [replacement[[0,1,2]],replacement[[2,3,0]]]
        expected = [f for i,x in enumerate(original) for f in edited.get(i,[x])]
        assert np.array(expected).tobytes()==faces(target).tobytes()
    assert before.tolist()==decision['before'] and after.tolist()==decision['after']
    assert worst==decision['max_squared_over_4096']
    report = dict(source_sha256=plan['source'],mesh_sha256=archive_digest(result).hex(),groups=len(decision['ids']),before=before.tolist(),after=after.tolist(),max_squared_pixels=f'{worst}/{SCALE**2}',upper_bound_pixels=sqrt(worst)/SCALE)
    if appearance:
        report.update(groups_with_edge_over_one_pixel=wide_patches,savings_from_those_groups=wide_savings,max_replacement_edge_pixels=sqrt(longest_edge_squared))
    return report


if __name__=='__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ('source','plan','result','report'):
        parser.add_argument(key,type=Path)
    args = parser.parse_args()
    report = certify(args.source,args.plan,args.result)
    args.report.write_text(json.dumps(report,indent=2)+'\n')
    print(report)
