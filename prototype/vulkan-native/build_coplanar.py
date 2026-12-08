"""Build positive-area overlapping native coplanar triangles, not edge neighbors."""
from collections import defaultdict,Counter
from pathlib import Path
import argparse,math,struct
import numpy as np

p=argparse.ArgumentParser()
p.add_argument('mesh');p.add_argument('material');p.add_argument('output')
args=p.parse_args()
raw=Path(args.mesh).read_bytes(); mat=np.frombuffer(Path(args.material).read_bytes(),dtype='<u4')
magic,nodes,n,m=struct.unpack_from('<4sIII',raw)
assert magic==b'PBM1'
rawtri=np.frombuffer(raw,dtype='<u4',count=n*16,offset=16+40*nodes).reshape(n,16)
source=rawtri[:,:9].view('<f4').reshape(n,3,3)
geometry=source.astype(np.float64)
normal=np.cross(geometry[:,1]-geometry[:,0],geometry[:,2]-geometry[:,0])
axes=np.argmax(np.abs(normal),axis=1)
main=normal[np.arange(n),axes]
valid=np.abs(main)>1e-12
scaled=np.divide(normal,main[:,None],out=np.zeros_like(normal),where=valid[:,None])
plane=np.einsum('ij,ij->i',scaled,geometry[:,0])
# Round-off tolerance in the grouping key only: the narrow phase always checks
# mutual support distances, so a candidate cannot merge distinct close planes.
coeffs=np.round(scaled,8)
support=np.round(plane,8)
noncardinal=np.flatnonzero(np.any((scaled!=0)&(scaled!=1),axis=1))
edges=np.empty((n,3,2),np.float64)
for axis in range(3):
    mask=(axes==axis)
    edges[mask]=source[mask][:,:,[b for b in range(3) if b!=axis]]
lo=np.min(edges,axis=1)
hi=np.max(edges,axis=1)
cellLo=np.floor(lo+1e-10).astype(np.int32)
cellHi=np.ceil(hi-1e-10).astype(np.int32)
active=valid&np.all(hi>lo,axis=1)
active=np.flatnonzero(active)
groups=defaultdict(list)
EPS=1e-10
for tid in active.tolist():
    axis=int(axes[tid]); p=float(support[tid]); slopes=tuple(coeffs[tid])
    for i in range(cellLo[tid,0],cellHi[tid,0]):
        for j in range(cellLo[tid,1],cellHi[tid,1]):
            groups[axis,p,slopes,i,j].append(tid)
mirrored=defaultdict(set)
projected=edges.tolist()
def interior_overlaps(a,b):
    for poly in (a,b):
        for i in range(3):
            a0,a1=poly[i],poly[(i+1)%3]
            x=a1[1]-a0[1];y=a0[0]-a1[0]
            l=[x*p+y*q for p,q in a]
            r=[x*p+y*q for p,q in b]
            if min(max(l),max(r))-max(min(l),min(r)) <= EPS:return False
    return True
for ids in groups.values():
    if len(ids)<2:continue
    for order,first in enumerate(ids):
        for other in ids[order+1:]:
            # Complementary triangle edges don't overlap with positive area.
            if other not in mirrored[first] and interior_overlaps(projected[first],projected[other]):
                if abs(plane[first]-plane[other])>2e-8 or np.max(np.abs(scaled[first]-scaled[other]))>2e-9:continue
                mirrored[first].add(other);mirrored[other].add(first)
bins=Counter(len(v) for v in mirrored.values() if len(v))
material_pair=Counter()
offsets=np.zeros(n+1,dtype='<u4')
peers=np.empty(sum(k*v for k,v in bins.items()),dtype='<u4')
at=0
for i in range(n):
    selected=sorted(mirrored.get(i,()))
    if selected:
        a=int(mat[4+8*int(rawtri[i,15])+3])
        for j in selected:
            if i<j:material_pair[(a,int(mat[4+8*int(rawtri[j,15])+3]))]+=1
    offsets[i]=at
    peers[at:at+len(selected)]=selected
    at+=len(selected)
offsets[n]=at
assert at==len(peers) and np.all(offsets[1:]>=offsets[:-1])
with Path(args.output).open('xb') as out:
    out.write(struct.pack('<4sIII',b'PBC1',n,len(peers),0))
    out.write(offsets.tobytes());out.write(peers.tobytes())
print('PRISM_CONTACT_BUILD', 'triangles',n,'noncardinalIncluded',len(noncardinal),'buckets',len(groups),
      'overlapping',sum(bins.values()),'links',len(peers),'perTriangle',sorted(bins.items()),'layerPairs',dict(material_pair))
