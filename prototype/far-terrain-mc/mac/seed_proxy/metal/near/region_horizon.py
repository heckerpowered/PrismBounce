"""Join a chunk-aligned seed solve to an independent angular domain."""
import math
import shutil
import numpy as np


def split(values):
    high=values.astype('<f4')
    return np.stack((high,(values-high).astype('<f4')),axis=-1)


def chunk_boundary(eye,radius,angles):
    # A tile is present when its center is within the diagonal-padded
    # radius. This is the same ownership rule as run_region.domain. Every
    # ray has a contiguous prefix in the disk. Start at the guaranteed
    # interior and walk just the boundary instead of sampling each tile.
    limit=radius+math.sqrt(128.)
    x0,z0=eye
    def inside(x,z):
        return math.hypot(x*16+8-x0,z*16+8-z0)<=limit
    corners=set()
    for x in range(math.floor((x0-limit-8)/16),math.ceil((x0+limit-8)/16)+1):
        square=limit**2-(x*16+8-x0)**2
        if square<0:
            continue
        dz=math.sqrt(square)
        for z in (math.ceil((z0-dz-8)/16),math.floor((z0+dz-8)/16)+1):
            corners.update(((x,z),(x+1,z)))
    turns=[]
    for x,z in corners:
        if sum(inside(x+i,z+j) for i in (-1,0) for j in (-1,0)) not in (1,3):
            continue
        a=math.atan2(16*x-x0,16*z-z0)
        if angles[0]<a<angles[-1]:
            turns.append(a)
    merged=np.unique(np.concatenate((angles,turns)))
    edges=[]
    for a in merged:
        sx,sz=math.sin(a),math.cos(a)
        r=radius-1.e-5
        x=math.floor((x0+r*sx)/16)
        z=math.floor((z0+r*sz)/16)
        while inside(x,z):
            tx=(16*(x+int(sx>0))-x0)/sx if sx else math.inf
            tz=(16*(z+int(sz>0))-z0)/sz if sz else math.inf
            r=min(tx,tz)
            if abs(tx-r)<1.e-8:
                x+=1 if sx>0 else -1
            if abs(tz-r)<1.e-8:
                z+=1 if sz>0 else -1
        if not radius-1.e-6<=r<=radius+math.sqrt(512.)+1.e-6:
            raise ValueError('Inconsistent near boundary')
        edges.append(r)
    return merged,np.array(edges)


def configure(root,view,wide,foreground,radius):
    if not foreground:
        raise ValueError('A live view is required for full-scene generation')
    for name in ('eye.bin','matrices.bin'):
        if (view/name).read_bytes()!=(wide/name).read_bytes():
            raise ValueError('Different near and outer projections')
    camera=np.fromfile(wide/'camera.bin','<f4')
    near=np.fromfile(view/'camera.bin','<f4')
    if camera.shape!=(24,) or not np.array_equal(np.delete(camera,19),np.delete(near,19)):
        raise ValueError('Different near and outer cameras')
    end=float(camera[19])
    source=np.fromfile(wide/'radii.bin','<f4').reshape(-1,2).astype(float).sum(axis=1)
    if not 32<=radius<end-64 or not np.all(np.diff(source)>0) or source[-1]!=end or (len(source)-1)%16:
        raise ValueError('Invalid radial interval')
    # Realign to a multiple of sixteen cells, preserving every full outer
    # interval and distributing any remainder over the first partial tile.
    begin=(int(np.searchsorted(source,radius,side='right'))-1)//16*16
    radii=source[begin:].copy()
    radii[:16]=np.geomspace(radius,radii[16],17)[:-1]
    base=np.fromfile(wide/'bearings.bin','<f4').reshape(-1,3,2).astype(float).sum(axis=2)
    angles=np.arctan2(base[:,0],base[:,1])
    if not np.all(np.diff(angles)>0):
        raise ValueError('Expected an ordered angular field')
    eye=np.fromfile(view/'eye.bin','<f4').astype(float)
    angles,edges=chunk_boundary((eye[:3]-eye[4:7])[[0,2]],radius,angles)
    out=root/'horizon-view'
    out.mkdir()
    for name in ('eye.bin','matrices.bin','camera.bin','atlas.bin'):
        shutil.copyfile(wide/name,out/name)
    # No saved depth, mesh, material sample or visibility mask is copied.
    (root/'live-view').symlink_to(foreground.resolve(strict=True),target_is_directory=True)
    split(radii).tofile(out/'radii.bin')
    np.concatenate((split(np.sin(angles)),split(np.cos(angles)),split(edges)),axis=1).tofile(out/'bearings.bin')
    angles.astype('<f4').tofile(out/'angles.bin')
    np.array([edges.min(),edges.max()],'<f4').tofile(out/'limits.bin')
    return dict(start_blocks=radius,end_blocks=end,edge_blocks=[float(edges.min()),float(edges.max())],angular_intervals=len(edges)-1,radial_intervals=len(radii)-1)
