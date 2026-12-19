"""Cut the sampled chunk footprints out of the coarse surface before inserting the native meshes."""
import numpy as np
import archive_io as mesh
from bake_outer import VERTEX

def clip(poly,axis,bound,sign):
    result=[]
    for a,b in zip(poly,poly[1:]+poly[:1]):
        da=(a[axis]-bound)*sign;db=(b[axis]-bound)*sign
        if da>=0: result.append(a)
        if (da>0 and db<0) or (da<0 and db>0):
            point=a+(b-a)*(da/(da-db));point[axis]=bound
            result.append(point)
    return result

def area_xz(poly):
    if len(poly)<3:return 0
    p=np.asarray(poly); x=p[:,0]-p[0,0]; z=p[:,2]-p[0,2]
    return abs(x@np.roll(z,-1)-z@np.roll(x,-1))

def outside(poly,box):
    planes=[(0,box[0],1),(0,box[2],-1),(2,box[1],1),(2,box[3],-1)]
    inside=poly
    pieces=[]
    for axis,bound,sign in planes:
        fragment=clip(inside,axis,bound,-sign)
        if area_xz(fragment)>0:pieces.append(fragment)
        inside=clip(inside,axis,bound,sign)
        if not area_xz(inside):return [poly]
    return pieces

def cut_field(rows,bounds):
    for key,layer,count,width,v,ix in rows:
        x,_,z=mesh.origin(key)
        verts=np.frombuffer(v,VERTEX)
        tri=np.frombuffer(ix,'<u'+str(width)).reshape(-1,3)
        pos=verts['pos'].astype('f8')[:,[0,2]]
        lo=pos.min(0)+[x,z]; hi=pos.max(0)+[x,z]
        local=bounds[(bounds[:,0]<hi[0])&(bounds[:,2]>lo[0])&(bounds[:,1]<hi[1])&(bounds[:,3]>lo[1])] - [x,z,x,z]
        if len(local)==0:
            yield key,layer,count,width,v,ix
            continue
        low=pos[tri].min(1); high=pos[tri].max(1)
        hits=(low[:,0,None]<local[:,2])&(high[:,0,None]>local[:,0])&(low[:,1,None]<local[:,3])&(high[:,1,None]>local[:,1])
        replacements={}; additions=[]; offset=len(verts)
        for i in np.flatnonzero(hits.any(1)):
            src=verts[tri[i]]; assert np.all(src['colour']==src['colour'][0]) and np.all(src['light']==src['light'][0])
            polygon=list(np.column_stack((src['pos'],src['uv'])).astype('f8'))
            remaining=[polygon]
            for box in local[hits[i]]:
                remaining=[p for previous in remaining for p in outside(previous,box)]
            if len(remaining)==1 and remaining[0] is polygon:continue
            indices=[]
            for poly in remaining:
                p=np.asarray(poly); records=np.full(len(p),src[0],dtype=VERTEX)
                records['pos']=p[:,:3];records['uv']=p[:,3:];additions.append(records)
                for n in range(1,len(p)-1):indices.extend((offset,offset+n,offset+n+1))
                offset+=len(p)
            replacements[i]=indices
        if not replacements:
            yield key,layer,count,width,v,ix
            continue
        index=np.array([s for i,triangle in enumerate(tri) for s in replacements.get(i,triangle)],dtype='<u4')
        if not len(index):continue
        used,inverse=np.unique(index,return_inverse=True)
        data=np.concatenate([verts,*additions])[used]
        width=2 if len(data)<=65536 else 4
        yield key,layer,len(index),width,data.tobytes(),inverse.astype('<u'+str(width)).tobytes()

