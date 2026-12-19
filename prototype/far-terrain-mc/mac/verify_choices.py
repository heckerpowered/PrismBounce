"""Verify a sampled merge-catalogue lower bound and its feasible archive."""
import argparse
from collections import defaultdict
from fractions import Fraction
from functools import lru_cache
import json
from pathlib import Path

import numpy as np
from scipy.sparse import csr_matrix
from merge_projected import VERTEX, archive_digest, faces, in_band, load_view, origin


def exact_projector(view):
    w,h=view[6:8]
    r=np.asarray([Fraction(x) for x in view[8:24]],object).reshape(4,4).T[:3,:3]
    p=view[24:]
    mat=[r[0]*Fraction(p[0]), -r[1]*Fraction(p[5]), -r[2]]
    den=max(c.denominator for row in mat for c in row)
    m=[[int(x*den) for x in row] for row in mat]
    eye=[v.as_integer_ratio() for v in view[:3]]
    @lru_cache(maxsize=150000)
    def project(pos):
        world=[v.as_integer_ratio() for v in pos]
        d=max(x[1] for x in world+eye)
        delta=[a*(d//b)-c*(d//e) for (a,b),(c,e) in zip(world,eye)]
        x,y,z=[sum(a*b for a,b in zip(row,delta)) for row in m]
        if z<=0:raise ValueError('Vertex crosses camera plane')
        return (4096*w*(z+x)//(2*z),4096*h*(z+y)//(2*z))
    return project


def verify_supports(source,plan,witnesses,ids,offsets,indices):
    _,_,_,view,rows=load_view(source)
    project=exact_projector(view); width=view[6]*8
    by_key=defaultdict(list)
    for k,(_,u,v,stage,_,_) in enumerate(witnesses):
        by_key[int(v)*width+int(u)].append((k,int(stage)))
    allowed=[set(indices[offsets[j]:offsets[j+1]]) for j in ids]
    by_row=defaultdict(list)
    for i,p in enumerate(plan['patches']):by_row[p['row']].append((i,p))
    for r,groups in by_row.items():
        row=rows[r];src=faces(row)['pos'];base=origin(row[0])
        for i,p in groups:
            old=src[p['members']]
            if row[1]==2: old=old[:,[0,1,2,2,3,0]].reshape(-1,3,3)
            new=np.frombuffer(bytes.fromhex(p['vertex']),VERTEX)['pos']
            if len(new)==4:new=new[[0,1,2,2,3,0]]
            vertices=np.concatenate((old,new.reshape(-1,3,3)))
            coords=np.array([project(tuple(float(x)+b for x,b in zip(v,base))) for v in vertices.reshape(-1,3)],dtype='i8').reshape(-1,3,2)
            # Flooring each exact projection costs <1/4096 px. The stated
            # 1/16-pixel raster envelope expands the component-wise box by 256.
            pad=257
            lo=(coords.min(axis=(0,1))-pad+511)//512
            hi=(coords.max(axis=(0,1))+pad)//512
            keys=[(u,v) for v in range(lo[1],hi[1]+1) for u in range(lo[0],hi[0]+1) if 0<=u<width and v*width+u in by_key]
            if not keys:continue
            points=np.array(keys)*512
            rect=((points>=coords.min(axis=1)[:,None]-pad)&(points<=coords.max(axis=1)[:,None]+pad)).all(axis=2)
            delta=points[None,None,:,:]-coords[:,:,None,:]
            edges=np.roll(coords,-1,axis=1)-coords
            if max(int(abs(delta).max()),int(abs(edges).max()))>=2**30:raise ValueError('Unsafe integer scale')
            cross=edges[:,:,None,0]*delta[:,:,:,1]-edges[:,:,None,1]*delta[:,:,:,0]
            slack=pad*abs(edges).sum(axis=2)[:,:,None]
            hit=(rect&((cross>=-slack).all(1)|(cross<=slack).all(1))).any(0)
            for j in np.flatnonzero(hit):
                u,v=keys[j]
                for k,stage in by_key[v*width+u]:
                    if (stage or row[1]!=2) and i not in allowed[k]:
                        raise ValueError('Clause omits a possible contributing group')


def verify(root,source,captures=None):
    plan=json.loads((root/'catalogue.json').read_text()); report=json.loads((root/'bounded.json').read_text())
    if archive_digest(source).hex()!=plan['source']:raise ValueError('Wrong base scene')
    _,_,_,view,rows=load_view(source)
    if list(view[6:8])!=plan['size']:
        raise ValueError('Catalogue resolution differs from the source')
    base_count=sum(row[2]//3 for row in rows if in_band(row[0],view,plan['minimum']))
    if report['baseline']!=base_count:raise ValueError('Incorrect baseline triangle count')
    members=defaultdict(set)
    for p in plan['patches']:
        r=p['row'];row=rows[r];source_ids=set(p['members'])
        count=row[2]//(6 if row[1]==2 else 3)
        if (not in_band(row[0],view,plan['minimum']) or p['layer']!=row[1]
            or len(source_ids)!=len(p['members']) or not source_ids or min(source_ids)<0 or max(source_ids)>=count
            or source_ids & members[r]):raise ValueError('Invalid or overlapping merge members')
        members[r].update(source_ids)
    with np.load(root/'bounded-dual.npz') as f:
        offsets,indices,coeff,rhs,weight,savings=[f[k] for k in ('offsets','indices','coefficients','rhs','dual','savings')]
    calculated=[len(p['members'])*(2 if p['layer']==2 else 1)-(len(bytes.fromhex(p['vertex']))//VERTEX.itemsize-2) for p in plan['patches']]
    if not np.array_equal(savings,calculated):raise ValueError('Incorrect triangle costs')
    evidence=np.load(root/'witnesses.npz')
    ids=np.flatnonzero(weight)
    witness=evidence['witness'];probe=evidence['probe']
    if len(witness)!=len(ids) or np.any(weight<0):raise ValueError('Incomplete dual evidence')
    states=np.unpackbits(evidence['states'],axis=1,bitorder='little')[:,:len(savings)]
    for k,j in enumerate(ids):
        a,b=offsets[j:j+2]
        signs=coeff[a:b];variables=indices[a:b]
        if len(set(variables))!=len(variables) or not np.array_equal(signs,2*states[probe[k],variables].astype(int)-1) or rhs[j]!=1-np.count_nonzero(signs==-1):
            raise ValueError('Incorrect local choice vector')
        phase,u,v,stage=witness[k,:4]
        jitter=(4,4) if phase==-1 else (1+2*(phase%4),1+2*(phase//4))
        if not (-1<=phase<16 and 0<=u<8*view[6] and 0<=v<8*view[7] and (u%8,v%8)==jitter and stage in (0,1) and 0<=probe[k]<len(states)):
            raise ValueError('Invalid witness address')
        if witness[k,4]==witness[k,5]:raise ValueError('Witness colors are identical')
    verify_supports(source,plan,witness,ids,offsets,indices)
    if captures is not None:
        for t,tag in enumerate(evidence['tags']):
            for phase in range(-1,16):
                for stage,name in enumerate(('OPAQUE','TRANSLUCENT')):
                    ix=np.flatnonzero((probe==t)&(witness[:,0]==phase)&(witness[:,3]==stage))
                    if not len(ix):continue
                    x=witness[ix,1]//8;y=plan['size'][1]-1-witness[ix,2]//8
                    tail='' if phase<0 else '-s'+str(phase)
                    for c,side in enumerate(('original','proxy')):
                        raw=np.fromfile(captures/f'{tag}{tail}-{name}-{side}.rgba','<u4').reshape(plan['size'][::-1])
                        if not np.array_equal(raw[y,x],witness[ix,4+c]):raise ValueError('Readback mismatch')
    mat=csr_matrix((coeff,indices,offsets),shape=(len(rhs),len(savings)))
    scale=report['proof']['denominator']
    if scale<=0:raise ValueError('Invalid dual scale')
    extra=np.maximum(0,mat.T@weight-scale*savings)
    numerator=int(weight@rhs-extra.sum())
    lower=int(report['baseline']-savings.sum()-((-numerator)//scale))
    if lower!=report['lower']:raise ValueError('Incorrect lower bound')
    print('Verified lower bound',lower,'using',len(ids),'nofog counterexamples')


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('directory',type=Path);p.add_argument('source',type=Path)
    p.add_argument('--captures',type=Path)
    a=p.parse_args();verify(a.directory,a.source,a.captures)
