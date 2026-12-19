"""Cull polar grid cells using only the camera, inner opaque depth and legal terrain heights."""
from dataclasses import dataclass
import numpy as np

@dataclass
class Rays:
    columns: list
    count: int

def rays_for_grid(camera, angles, radii, depth_frames, pixel_pad=.065):
    """Map each potentially visible sample footprint to all intersected polar azimuth bins.

    Depth frames are top-down D32 from the inner opaque mesh, center then 4x4 offsets.
    A constant-depth clear frame is also valid and disables inner occlusion.
    """
    w,h=camera['width'],camera['height']
    eye_y=camera['eye'][1]
    projection=np.array(camera['projection']).reshape(4,4).T
    rotation=np.array(camera['rotation']).reshape(4,4).T[:3,:3]
    inverse=np.linalg.inv(rotation)
    # Use interval bounds for all 4 corners of the subpixel raster footprint.
    dx=inverse[:,0]*(2/(w*projection[0,0]))
    dy=inverse[:,1]*(-2/(h*projection[1,1]))
    extent=(abs(dx)+abs(dy))*pixel_pad+1e-7
    low,high=-65.,333.  # includes the reference's 12-block canopy above world height
    margin=np.cos(np.diff(angles).max()/2)
    near=radii[0]*margin-.6
    corner=np.array([[near*np.sin(az),y-eye_y,near*np.cos(az)] for az in angles for y in (low,high)])
    cam=corner@rotation.T
    py=h/2*(1-projection[1,1]*cam[:,1]/-cam[:,2])
    y0=max(0,int(np.floor(py.min()-pixel_pad-2)))
    y1=min(h,int(np.ceil(py.max()+pixel_pad+2)))
    members=[[] for _ in range(len(angles)-1)]
    count=0
    for i in range(17):
        ox,oy=(.5,.5) if i==0 else (((i-1)%4+.5)/4,((i-1)//4+.5)/4)
        xx,yy=np.meshgrid(np.arange(w)+ox,np.arange(y0,y1)+oy)
        camera_ray=np.stack(((2*xx/w-1)/projection[0,0],(1-2*yy/h)/projection[1,1],-np.ones_like(xx)),axis=-1)
        u=(camera_ray@inverse.T).reshape(-1,3)
        hor=np.hypot(u[:,0],u[:,2])
        low_h=np.hypot(np.maximum(0,abs(u[:,0])-extent[0]),np.maximum(0,abs(u[:,2])-extent[2]))
        high_h=np.hypot(abs(u[:,0])+extent[0],abs(u[:,2])+extent[2])
        v0,v1=u[:,1]-extent[1],u[:,1]+extent[1]
        ymin=np.minimum(v0/low_h,v0/high_h)
        ymax=np.maximum(v1/low_h,v1/high_h)
        dep=depth_frames[i][y0:y1].ravel() if depth_frames is not None else np.zeros(len(u))
        # Allow four float ULPs at NDC=1 for clip arithmetic and depth conversion.
        # A positive depth with an indistinguishable far fragment remains a candidate.
        dz=dep.astype('f8')-4*np.spacing(np.float32(1.0))/2
        max_r=np.full(len(u),radii[-1]+1.)
        np.divide(projection[2,3]*high_h,2*dz+projection[2,2]-1,out=max_r,where=dz>0)
        keep=(max_r>=near)&(np.minimum(near*ymin,radii[-1]*ymin)<=high-eye_y)&(np.maximum(near*ymax,radii[-1]*ymax)>=low-eye_y)
        angle=np.arctan2(u[:,0],u[:,2])
        mid=(angles[0]+angles[-1])/2
        angle=mid+(angle-mid+np.pi)%(2*np.pi)-np.pi
        da=np.arcsin(np.hypot(extent[0],extent[2])/low_h)+1e-7
        left=np.searchsorted(angles,angle-da,side='left')-1
        right=np.searchsorted(angles,angle+da,side='right')
        for k in np.flatnonzero(keep):
            for c in range(max(0,left[k]),min(len(members),right[k])):
                members[c].append((ymin[k],ymax[k],max_r[k]))
        count+=int(keep.sum())
    return Rays([np.asarray(m).reshape(-1,3) for m in members],count)

def select_cells(radii, angles, rays, eye_y, height_bounds=None, floors=None):
    n=len(angles)-1
    lo=radii[:-1]*np.cos(np.diff(angles).max()/2)-.6
    hi=radii[1:]+.6
    selected=[]
    for c,m in enumerate(rays.columns):
        if not len(m):continue
        low,high=(-65.,333.) if height_bounds is None else (height_bounds[0][:,c,None],height_bounds[1][:,c,None])
        ymin=eye_y+np.minimum(lo[:,None]*m[:,0],hi[:,None]*m[:,0])
        ymax=eye_y+np.maximum(lo[:,None]*m[:,1],hi[:,None]*m[:,1])
        possible=(ymin<=high)&(ymax>=low)&(lo[:,None]<=m[:,2])
        keep=possible.any(1)
        if floors is not None:
            floors[keep,c]=np.min(np.where(possible[keep],ymin[keep],np.inf),axis=1)
        selected.append(np.flatnonzero(keep)*n+c)
    return np.sort(np.concatenate(selected)) if selected else np.empty(0,np.int64)
