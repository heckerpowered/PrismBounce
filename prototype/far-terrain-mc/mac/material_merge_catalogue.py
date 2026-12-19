"""Extend a disjoint merge catalogue with spatial neighbors sharing a plane, UV orientation and material attributes."""
import argparse
from collections import defaultdict
import json
from pathlib import Path

import numpy as np
from merge_projected import Camera, archive_digest, faces, in_band, load_view, origin, replacement


def build_catalogue(source, previous, excluded):
    plan=json.loads(previous.read_text())
    if archive_digest(source).hex()!=plan['source']:
        raise ValueError('Candidate catalogue does not match source')
    rejected=set(json.loads(excluded.read_text()))
    selected=[p for i,p in enumerate(plan['patches']) if i not in rejected]
    occupied=defaultdict(set)
    for p in selected:occupied[p['row']].update(p['members'])
    _,_,dist,view,rows=load_view(source)
    camera=Camera(view)
    for r,row in enumerate(rows):
        key,layer=row[:2]
        if not in_band(key,view,plan['minimum']):continue
        data=faces(row)
        pos=data['pos']
        flat=np.ptp(pos,axis=1)==0
        normals=np.cross(pos[:,1]-pos[:,0],pos[:,2]-pos[:,0])
        axis=flat.argmax(axis=1)
        signs=np.sign(normals[np.arange(len(axis)),axis])
        uv=data['uv']
        umin,umax=uv.min(axis=1),uv.max(axis=1)
        groups=defaultdict(list)
        tint=data['colour'];light=data['light']
        shade=np.column_stack([((tint>>shift)&255).mean(axis=1)//24 for shift in (0,8,16)]+[((light>>shift)&65535).mean(axis=1)//32 for shift in (0,16)])
        for i in np.flatnonzero((flat.sum(axis=1)==1)&(signs!=0)):
            if i in occupied[r]:continue
            a=axis[i]
            # Encode native atlas orientation independently of the chosen quad diagonal.
            coords=pos[i][:,[(a+1)%3,(a+2)%3]]
            jacobian=np.linalg.solve(coords[1:3]-coords[0],uv[i,1:3]-uv[i,0])
            code=(a,signs[i],pos[i,0,a],*umin[i],*umax[i],*np.sign(jacobian).ravel(),*shade[i])
            groups[code].append(int(i))
        xy=camera.screen(pos.mean(1,dtype='f8')+origin(key))
        for group,items in groups.items():
            while len(items)>1:
                first=items[0]
                closest=sorted(items,key=lambda j: (sum((xy[j]-xy[first])**2),j))[:6]
                used=set(closest);items=[j for j in items if j not in used]
                verts,box=replacement(data[closest],group[0],np.array(origin(key)),layer,camera,image_driven=True)
                selected.append(dict(row=r,layer=layer,members=closest,vertex=verts.tobytes().hex(),bounds=box.tolist()))
    plan['selection']='appearance'
    plan['patches']=selected
    return plan


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    for key in ('source','previous','excluded','output'):p.add_argument(key,type=Path)
    args=p.parse_args()
    with args.output.open('x') as out:json.dump(build_catalogue(args.source,args.previous,args.excluded),out,separators=(',',':'))
