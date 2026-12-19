"""Build only camera, native ownership/depth and seed-independent radial sampling inputs."""
from pathlib import Path
import json, math
import numpy as np
import argparse
parser=argparse.ArgumentParser(description=__doc__)
parser.add_argument('native',type=Path,help='Fresh native-only capture with 17 OpenGL depth planes, camera and chunk coordinates')
parser.add_argument('atlas',type=Path,help='Default resource-pack atlas rectangles')
parser.add_argument('view',type=Path,help='Seed-independent inputs for the full-view generator')
parser.add_argument('--radius-blocks',type=int,choices=(1536,2000000),default=2000000,help='End the band at this horizontal distance in blocks')
args=parser.parse_args()
native,view=args.native,args.view
view.mkdir(parents=True,exist_ok=True)
cam=json.loads((native/'native-camera.json').read_text())
if (cam['width'],cam['height'],cam['seed'],cam['renderDistanceChunks'])!=(960,540,123456789,16) or cam['eye']!=[3072.5,151.999999881,512.5] or (cam['yaw'],cam['pitch'])!=(77,9) or abs(cam['verticalFov']-60)>1e-5:
    raise ValueError('Expected the fixed M3 camera and the native 16-chunk capture')
cx,cy,cz=cam['eye']
tracked=set(map(tuple,np.loadtxt(native/'vanilla-footprint.txt',dtype=int)))
# Insert boundary turns so each initial edge lies on one native chunk side.
corners=set()
for x,z in tracked:
    for u,v in ((x,z),(x+1,z),(x,z+1),(x+1,z+1)):
        neighbors=sum((u+i,v+j) in tracked for i,j in ((-1,-1),(-1,0),(0,-1),(0,0)))
        if neighbors in (1,3): corners.add((16*u,16*v))
mid=math.radians(-cam['yaw'])
delta=1.64/1536
lateral=math.ceil(.09/delta)
angles=np.unique(np.concatenate((mid+np.arange(-768-lateral,769+lateral)*delta,
    [a for x,z in corners if abs((a:=math.atan2(x-cx,z-cz))-mid)<.82+lateral*delta])))
# A ray leaves the connected native footprint at the final intersected rectangle.
rects=np.array([(x*16,z*16,(x+1)*16,(z+1)*16) for x,z in tracked],dtype='f8')
def exit_radius(a):
    direction=np.array([math.sin(a),math.cos(a)])
    t0=(rects[:,:2]-[cx,cz])/direction;t1=(rects[:,2:]-[cx,cz])/direction
    near=np.maximum(0,np.minimum(t0,t1).max(1));far=np.maximum(t0,t1).min(1)
    hits=sorted(zip(near[near<=far],far[near<=far]))
    end=0.
    for start,stop in hits:
        if start>end+1e-7:raise ValueError('Noncontiguous native footprint')
        end=max(end,stop)
    return end
edges=np.array(list(map(exit_radius,angles)))
assert edges.min()>128 and edges.max()<400
def pair(x):
    h=x.astype('<f4')
    return np.stack((h,(x-h).astype('<f4')),axis=-1)
np.concatenate((pair(np.sin(angles)),pair(np.cos(angles)),pair(edges)),axis=-1).tofile(view/'bearings.bin')
angles.astype('<f4').tofile(view/'angles.bin')
rings=[(512,1024,384),(1024,2048,384),(2048,5120,384),(5120,10240,320),(10240,20480,320),(20480,40960,320),(40960,51200,128),(51200,102400,384),(102400,204800,448),(204800,409600,384),(409600,819200,320),(819200,1024000,128),(1024000,2000000,384)]
if args.radius_blocks==1536:
    rings=[(512,1024,384),(1024,1536,224)]
r=np.concatenate([np.arange(256)*2.]+[np.geomspace(a,b,n+1)[:-1] for a,b,n in rings]+[[args.radius_blocks]])
pair(r).tofile(view/'radii.bin')
np.array([edges.min(),edges.max()],'<f4').tofile(view/'limits.bin')
rot=np.array(cam['rotation']).reshape(4,4).T[:3,:3]
p=cam['projection']
np.array([[*v,0] for v in np.linalg.inv(rot).T]+[[p[0],p[5],p[10],p[14]],[cx,cy,cz,r[-1]],[mid,0,0,0]],'<f4').tofile(view/'camera.bin')
np.asarray([*np.floor(cam['eye']),0,*(np.floor(cam['eye'])-cam['eye']),0],'<f4').tofile(view/'eye.bin')
np.asarray([cam['rotation'],p],'<f4').tofile(view/'matrices.bin')
atlas=json.loads(args.atlas.read_text())['atlas']
np.array([atlas[k] for k in ('grass_block_top','oak_leaves','spruce_leaves','stone','sand','snow','water_still','terracotta')],'<f4').tofile(view/'atlas.bin')
with (view/'native-depth.bin').open('wb') as out:
    for name in ['native']+[f'native-s{i}' for i in range(16)]:
        data=(native/(name+'-opaque.f32')).read_bytes()
        assert len(data)==960*540*4
        out.write(data)
print(dict(native_columns=len(tracked),native_boundary=[edges.min(),edges.max()],bearings=len(angles),radial_intervals=len(r)-1))
