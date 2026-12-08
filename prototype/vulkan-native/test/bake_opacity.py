"""Bake conservative four-state KHR micromaps from PBM1 indexed UV and MTL1 alpha.

The bird-curve coordinates use the discrete barycentric equations described by
OptiX API Reference optix_micromap_impl.h. For conservative sampling only the
micro-triangle's enclosing barycentric square is used, not its vertex ordering.
"""
from pathlib import Path
from collections import Counter
import argparse
import struct
import numpy as np


OPAQUE,TRANSPARENT,UNKNOWN=-2,-1,-4


def cells(level):
    mask=(1<<level)-1
    d=np.arange(1<<(2*level),dtype=np.uint32)
    b=[sum(((d>>(2*j+k))&1)<<j for j in range(level)) for k in range(2)]
    f=b[0].copy()
    g=(b[0]&~b[1]).copy()
    for step in (1,2,4,8):
        f^=f>>step
        g^=g>>step
    t=g^b[1]
    u=((f|b[0])^t)&mask
    v=(g^b[0])&mask
    w=((~f|b[0])^t)&mask
    backwards=(u^v^w^1)&1
    assert len(set(zip(u,v,backwards)))==len(u)
    assert np.all(u+v+backwards<=mask)
    return u,v,backwards


def bake(mesh_path,material_path,dest,level):
    raw=Path(mesh_path).read_bytes()
    magic,nodes,count,material_count=struct.unpack_from('<4sIII',raw)
    assert magic==b'PBM1'
    entries=np.frombuffer(raw,dtype='<u4',count=count*16,offset=16+40*nodes).reshape(-1,16)
    atlas=np.frombuffer(Path(material_path).read_bytes(),dtype='<u4')
    assert atlas[0]==0x314c544d and atlas[1]==material_count
    s=1<<level
    bary_u,bary_v,_=cells(level)
    indices=np.empty(count,dtype='<i4')
    alpha_cache={}
    key_to_map={}
    payloads=[]
    used=Counter()
    state_count=Counter()
    for i,tri in enumerate(entries):
        material=int(tri[15])
        m=4+8*material
        mode=int(atlas[m+3])
        if mode!=1:
            indices[i]=OPAQUE if mode==0 else TRANSPARENT
            continue
        if material not in alpha_cache:
            w,h,offset=map(int,atlas[m:m+3])
            start=int(atlas[2])+offset
            alpha=(atlas[start:start+w*h].reshape((h,w))>>24)>=128
            prefix=np.zeros((h+1,w+1),dtype=np.int32)
            prefix[1:,1:]=alpha.cumsum(0).cumsum(1)
            alpha_cache[material]=(w,h,alpha.shape,alpha.tobytes(),prefix)
        w,h,shape,alpha_key,prefix=alpha_cache[material]
        uv=tri[9:15].tobytes()
        key=(shape,alpha_key,uv)
        if key not in key_to_map:
            orig=np.frombuffer(uv,dtype='<f4').astype(np.float64).reshape((3,2))
            delta_u,delta_v=(orig[1:]-orig[0])/s
            q0=orig[0]+bary_u[:,None]*delta_u+bary_v[:,None]*delta_v
            # Contains both possible triangle orientations; edge texels within a floating
            # point error are conservatively included. Known states cannot cross alpha edges.
            low=q0+np.minimum(delta_u,0)+np.minimum(delta_v,0)
            high=q0+np.maximum(delta_u,0)+np.maximum(delta_v,0)
            lo=np.clip(np.floor((low-2e-6)*[w,h]).astype(np.int64),0,[w-1,h-1])
            hi=np.clip(np.floor((high+2e-6)*[w,h]).astype(np.int64),0,[w-1,h-1])
            x0,y0=lo.T
            x1,y1=hi.T
            bright=prefix[y1+1,x1+1]-prefix[y1+1,x0]-prefix[y0,x1+1]+prefix[y0,x0]
            area=(y1-y0+1)*(x1-x0+1)
            state=np.where(bright==0,0,np.where(bright==area,1,3)).astype(np.uint8)
            if np.all(state==0):value=TRANSPARENT
            elif np.all(state==1):value=OPAQUE
            elif np.all(state==3):value=UNKNOWN
            else:
                value=len(payloads)
                packed=state.reshape((-1,4))<<np.array([0,2,4,6],dtype=np.uint8)
                payloads.append(np.bitwise_or.reduce(packed,axis=1).tobytes())
                for state_id,state_freq in zip(*np.unique(state,return_counts=True)):
                    state_count[int(state_id)]+=int(state_freq)
            key_to_map[key]=value
        value=key_to_map[key]
        indices[i]=value
        used[value]+=1
    with Path(dest).open('xb') as out:
        out.write(struct.pack('<4sIII',b'PBO1',count,level,len(payloads)))
        out.write(indices.tobytes())
        for p in payloads:out.write(p)
    print("PRISM_OMM_BAKE_PASS triangles",count,"level",level,"unique",len(payloads),
          "mapped cutouts",sum(n for i,n in used.items() if i>=0),"fallback-only cutouts",used[UNKNOWN],
          "unique map states",sorted(state_count.items()),"bytes",Path(dest).stat().st_size)


if __name__=='__main__':
    args=argparse.ArgumentParser()
    args.add_argument('mesh')
    args.add_argument('materials')
    args.add_argument('output')
    args.add_argument('--level',type=int,default=5,choices=range(1,9))
    c=args.parse_args()
    assert all(np.array_equal(actual,required) for actual,required in zip(cells(1),
        [[0,0,1,0],[0,0,0,1],[0,1,0,0]]))
    bake(c.mesh,c.materials,c.output,c.level)
