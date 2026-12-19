"""Produce seed-independent camera constants and radially spaced LOD knots."""
import argparse,json,struct
from pathlib import Path
import numpy as np
p=argparse.ArgumentParser();p.add_argument('inputs',type=Path);p.add_argument('out',type=Path);p.add_argument('mode',choices=('extend','rebuild'));p.add_argument('--clear',action='store_true')
a=p.parse_args();a.out.mkdir(exist_ok=True,parents=True)
cam=json.loads((a.inputs/'camera.json').read_text());assert (cam['width'],cam['height'])==(960,540)
eye=np.array(cam['eye']);ang=np.deg2rad(-cam['yaw'])+np.linspace(-.82,.82,1537)
r=np.geomspace(1024000,2000000,385)
if a.mode=='rebuild':
    ends=[6400,12800,25600,51200,64000]
    r=np.concatenate([np.geomspace(16*x,16*y,n+1)[:-1] for x,y,n in zip(ends,ends[1:],(448,384,320,128))]+[r])
def wide(v):
    hi=v.astype('<f4');return np.stack([hi,(v-hi).astype('<f4')],axis=-1)
wide(r).tofile(a.out/'radii.bin');np.concatenate([wide(np.sin(ang)),wide(np.cos(ang))],axis=1).tofile(a.out/'angles.bin')
inv=np.linalg.inv(np.array(cam['rotation']).reshape(4,4).T[:3,:3]);proj=cam['projection']
np.array([[*v,0] for v in inv.T]+[[proj[0],proj[5],proj[10],proj[14]],[*eye,r[-1]],[ang[0],1536/1.64,0,r[0]]],dtype='<f4').tofile(a.out/'camera.bin')
depth=np.load(a.inputs/(a.mode+'-depth.npz'))['strip']
if a.clear:depth=np.zeros_like(depth)
depth.astype('<f4').tofile(a.out/'depth.bin')
atlas=json.loads((a.inputs/'atlas.json').read_text())['atlas']
np.array([atlas[k] for k in ('grass_block_top','oak_leaves','spruce_leaves','stone','sand','snow','water_still','terracotta')],'<f4').tofile(a.out/'atlas.bin')
