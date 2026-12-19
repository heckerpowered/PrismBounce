"""Conservative sample supports and disjoint GPU probes for a fixed merge catalogue."""
from collections import defaultdict

import numpy as np
from merge_projected import Camera, VERTEX, faces, origin, load_view


def sample_supports(source, plan, pad=1/16+1/256):
    _,_,_,view,rows=load_view(source)
    camera=Camera(view)
    width,height=view[6:8]
    by_row=defaultdict(list)
    for index,patch in enumerate(plan['patches']):
        by_row[patch['row']].append((index,patch))
    support=defaultdict(list)
    for r,batch in by_row.items():
        row=rows[r];start=origin(row[0]);old=faces(row)['pos']
        for i,p in batch:
            pos=old[p['members']]
            if row[1]==2:pos=pos[:,[0,1,2,2,3,0]].reshape(-1,3,3)
            new=np.frombuffer(bytes.fromhex(p['vertex']),VERTEX)['pos']
            if len(new)==4:new=new[[0,1,2,2,3,0]]
            tri=camera.screen(np.concatenate((pos,new.reshape(-1,3,3))).astype(float)+start)
            lo=np.maximum(0,np.ceil((tri.min(axis=(0,1))-pad)*8).astype(int))
            hi=np.minimum([width*8-1,height*8-1],np.floor((tri.max(axis=(0,1))+pad)*8).astype(int))
            x,y=np.meshgrid(np.arange(lo[0],hi[0]+1),np.arange(lo[1],hi[1]+1))
            valid=((x%2==1)&(y%2==1))|((x%8==4)&(y%8==4))
            x,y=x[valid],y[valid]
            points=np.column_stack((x,y))/8.
            if not len(points):continue
            bbox=((points>=tri.min(axis=1)[:,None]-pad)&(points<=tri.max(axis=1)[:,None]+pad)).all(axis=2)
            # If rasterized vertices shift by at most pad on either axis,
            # every covered point lies in the original triangle plus that box.
            edges=np.roll(tri,-1,axis=1)-tri
            delta=points[None,None,:,:]-tri[:,:,None,:]
            cross=edges[:,:,None,0]*delta[:,:,:,1]-edges[:,:,None,1]*delta[:,:,:,0]
            slack=pad*abs(edges).sum(axis=2)[:,:,None]+1e-10
            hit=bbox&((cross>=-slack).all(axis=1)|(cross<=slack).all(axis=1))
            for idx in (y*width*8+x)[hit.any(axis=0)]:support[int(idx)].append(i)
    return support


def independent_probe(support,eligible,savings):
    samples=defaultdict(set)
    for ray,ids in support.items():
        for i in ids:
            if i in eligible:samples[i].add(ray)
    used=set()
    selected=[]
    for i in sorted(eligible,key=lambda i:(-savings[i]/max(1,len(samples[i])),i)):
        if used.isdisjoint(samples[i]):
            used.update(samples[i]);selected.append(i)
    return selected


def failing_configurations(prefix, selected, plan, support):
    """Record a witness for each local choice vector that disagrees with native RGBA8."""
    from pathlib import Path
    from merge_projected import SAMPLE_SUFFIXES
    width,height=plan['size']
    witnesses={}
    missing=0
    for i,suffix in enumerate(SAMPLE_SUFFIXES):
        ox,oy=(4,4) if i==0 else (1+2*((i-1)%4),1+2*((i-1)//4))
        for stage in ('OPAQUE','TRANSLUCENT'):
            images=[np.fromfile(Path(f'{prefix}{suffix}-{stage}-{side}.rgba'),'<u4').reshape(height,width)[::-1] for side in ('original','proxy')]
            a,b=images
            ys,xs=np.nonzero(a!=b)
            for y,x in zip(ys,xs):
                u,v=8*int(x)+ox,8*int(y)+oy
                ids=support.get(v*width*8+u,[])
                if stage=='OPAQUE':
                    ids=[j for j in ids if plan['patches'][j]['layer']!=2]
                if not any(selected[j] for j in ids):
                    missing+=1
                    continue
                clause=tuple(j+1 if selected[j] else -j-1 for j in ids)
                if clause not in witnesses:
                    witnesses[clause]=(i-1,u,v,int(stage=='TRANSLUCENT'),int(a[y,x]),int(b[y,x]))
    return witnesses,missing


def repair_relaxation(savings, clauses):
    """Return a rationally feasible dual for the minimum cost of undone edits."""
    from scipy.optimize import linprog
    from scipy.sparse import csr_matrix
    indices=[];signs=[];offsets=[0];rhs=[]
    for clause in sorted(clauses):
        rhs.append(1-sum(literal<0 for literal in clause))
        for literal in clause:
            indices.append(abs(literal)-1)
            signs.append(1 if literal>0 else -1)
        offsets.append(len(indices))
    m=csr_matrix((np.asarray(signs,'i8'),indices,offsets),shape=(len(rhs),len(savings)))
    rhs=np.asarray(rhs,'i8')
    fit=linprog(savings,A_ub=-m,b_ub=-rhs,bounds=(0,1),method='highs')
    if not fit.success: raise ValueError(fit.message)
    denominator=2**20
    weights=np.floor(np.maximum(0,-fit.ineqlin.marginals)*denominator).astype('i8')
    # Undo variables lie in [0,1]. Pay for any excess column load explicitly.
    slack=np.maximum(0,m.T@weights-savings*denominator)
    numerator=int(weights@rhs-slack.sum())
    return m,rhs,weights,numerator,denominator


def minimum_cost_probe(savings,matrix,rhs,time_limit=20):
    """Choose the next native GPU probe from the current integer relaxation."""
    from scipy.optimize import Bounds,LinearConstraint,milp
    n=len(savings)
    fit=milp(savings,integrality=np.ones(n,'u1'),bounds=Bounds(0,1),constraints=LinearConstraint(matrix,rhs,np.inf),options={'time_limit':time_limit,'mip_rel_gap':0.001})
    if fit.x is None:return None
    undo=fit.x>.5
    if np.any(matrix@undo.astype('i8')<rhs):raise ValueError('Infeasible repaired assignment')
    return ~undo


def choose_merges(source, catalogue, observations, output):
    """Bake an integer solver's next proposed combination for a native GPU replay."""
    import json
    from argparse import Namespace
    from tempfile import TemporaryDirectory
    from pathlib import Path
    from merge_projected import archive_digest, bake, in_band

    plan = json.loads(catalogue.read_text())
    if archive_digest(source).hex() != plan['source']:
        raise ValueError('Catalogue belongs to a different source mesh')
    _, _, _, view, rows = load_view(source)
    if list(view[6:8]) != plan['size']:
        raise ValueError('Catalogue and source resolutions differ')
    original_count = sum(row[2] // 3 for row in rows if in_band(row[0], view, plan['minimum']))
    savings = np.array([len(p['members']) * (2 if p['layer'] == 2 else 1) - (len(bytes.fromhex(p['vertex'])) // VERTEX.itemsize - 2) for p in plan['patches']], dtype='i8')
    support = sample_supports(source, plan)
    clauses = set()
    for decision, prefix in observations:
        state = np.zeros(len(savings), bool)
        state[json.loads(decision.read_text())['ids']] = True
        failures, missing = failing_configurations(prefix, state, plan, support)
        if missing:
            raise ValueError(f'{prefix}: {missing} failed samples outside the active edits; check the source replay and camera')
        clauses.update(failures)
    if clauses:
        matrix, rhs, _, numerator, scale = repair_relaxation(savings, clauses)
        selected = minimum_cost_probe(savings, matrix, rhs)
        if selected is None:
            raise RuntimeError('Solver did not find a feasible probe within the time limit')
        minimum_repairs = -((-numerator) // scale)
    else:
        minimum_repairs = 0
        selected = np.ones(len(savings), bool)
    lower = original_count - int(savings.sum()) + minimum_repairs
    with TemporaryDirectory() as scratch:
        exclude = Path(scratch) / 'excluded.json'
        exclude.write_text(json.dumps(np.flatnonzero(~selected).tolist()))
        bake(Namespace(source=source, plan=catalogue, output=output, reject=[], exclude=exclude, tag=None, colour_only=True))
    print(f'Catalogue lower bound {lower}, proposed triangles {original_count-int(savings[selected].sum())}. Replay the exported mesh to establish an upper bound.')


if __name__ == '__main__':
    import argparse
    from pathlib import Path
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('source', 'catalogue', 'output'):
        parser.add_argument(name, type=Path)
    parser.add_argument('--observation', action='append', nargs=2, metavar=('DECISION', 'CAPTURE_PREFIX'), type=Path, default=[])
    args = parser.parse_args()
    choose_merges(args.source, args.catalogue, args.observation, args.output)
