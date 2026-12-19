from collections import defaultdict
import numpy as np
from archive_io import read, write
from bake_outer import packed_origin

def assemble(root):
    header,radius,prior=read(root/'base.pxm')
    parts=defaultdict(list)
    for key,layer,n,width,v,ix in prior:
     parts[key,layer].append((v,np.frombuffer(ix,dtype='<u'+str(width)).astype('u4')))
    q=np.memmap(root/'quads.bin','<u4',mode='r').reshape(-1,32)
    order=np.lexsort((q[:,3],q[:,2].view('i4'),q[:,1].view('i4'),q[:,0].view('i4')))
    diff=np.any(q[order[1:],:4]!=q[order[:-1],:4],axis=1)
    starts=np.r_[0,1+np.flatnonzero(diff),len(q)]
    for a,b in zip(starts[:-1],starts[1:]):
     ids=order[a:b]; x,y,z,layer=map(int,q[ids[0],:4].view('i4'))
     v=np.ascontiguousarray(q[ids,4:]);ix=(4*np.arange(len(v),dtype='u4')[:,None]+np.array([0,1,2,2,3,0],'u4')).ravel()
     parts[packed_origin(x,y,z),layer].append((v,ix))
    rows=[]
    for (key,layer),draw in parts.items():
     vertices=[];indices=[];base=0
     for v,ix in draw:
      raw=memoryview(v).cast('B');vertices.append(raw);indices.append(ix+base);base+=len(raw)//28
     width=2 if base<=65536 else 4
     ix=np.concatenate(indices).astype('<u'+str(width))
     rows.append((key,layer,len(ix),width,b''.join(vertices),ix.tobytes()))
    write(header,radius,rows,root/'candidate.pxm')
    return len(q),len(rows)
