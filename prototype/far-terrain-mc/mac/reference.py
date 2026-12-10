"""Independent 3-axis, double-precision voxel DDA over the original saved block states.

Material records, texture pyramids and bake-time shape classifications are shared via PFS.
No PFS runs, bounds, ownership or traversal shader code are used. One pixel-center ray.
"""
import argparse
from pathlib import Path
import json
import math
import numpy as np
from PIL import Image
from numba import njit, prange


@njit
def tile_sample(tiles, sprite, u, v, lod, lut):
    offsets = (0, 256, 320, 336, 340)
    c = np.zeros(4)
    level = int(lod)
    for mip in range(level, min(level+1,4)+1):
        w = 16 >> mip
        ix = min(max(int(math.floor(w*u)),0),w-1)
        iy = min(max(int(math.floor(w*v)),0),w-1)
        p = tiles[sprite, offsets[mip]+iy*w+ix]
        a = float(p>>24)/255
        k = 1-(lod-level) if mip==level else lod-level
        c[0] += k*a*lut[p&255]
        c[1] += k*a*lut[(p>>8)&255]
        c[2] += k*a*lut[(p>>16)&255]
        c[3] += k*a
    return c


@njit
def material(state, face, bx, by, bz, x, z, lod, records, tiles, colors, lut, cross):
    if cross:
        face, u, v = 0,(bx-.05)/.90,1-by
    elif face==0: u,v=1-bz,1-by
    elif face==1: u,v=bz,1-by
    elif face==2: u,v=bx,bz
    elif face==3: u,v=bx,1-bz
    elif face==4: u,v=bx,1-by
    else: u,v=1-bx,1-by
    c = np.zeros(4)
    for i in range(2):
        layer = records[state,2+2*face+i]
        if i==1 and layer==0: break
        s=tile_sample(tiles,layer&0xffffff,u,v,lod,lut)
        kind = layer>>24
        if 0<kind<4: rgb=colors[kind-1,z,x]
        elif kind==4: rgb=0x619961
        elif kind==5: rgb=0x80a755
        elif kind==6: rgb=0x92c648
        else: rgb=0xffffff
        c[0]+=s[0]*lut[(rgb>>16)&255]
        c[1]+=s[1]*lut[(rgb>>8)&255]
        c[2]+=s[2]*lut[rgb&255]
        c[3]+=s[3]
    if c[3]>0:
        for i in range(3): c[i] /= c[3]
    return c


@njit
def at(blocks, valid, x,y,z):
    sy,sz,sx=blocks.shape
    if x<0 or x>=sx or y<0 or y>=sy or z<0 or z>=sz or not valid[z,x]:return 0
    return int(blocks[y,z,x])


@njit
def shape_height(blocks,valid,records,heights,state,x,y,z):
    if records[state,0]&2 and records[at(blocks,valid,x,y+1,z),0]&2:
        return 1.
    return heights[state]


@njit
def trace(o,d,cone,blocks,valid,records,heights,tiles,colors,lut):
    sy,sz,sx=blocks.shape
    dims=(sx,sy,sz)
    low,high=0.,1e30
    for a in range(3):
        if d[a]==0:
            if o[a]<0 or o[a]>=dims[a]:high=-1.
        else:
            t1=-o[a]/d[a];t2=(dims[a]-o[a])/d[a]
            low=max(low,min(t1,t2));high=min(high,max(t1,t2))
    cell=np.empty(3,np.int32);step=np.empty(3,np.int32)
    next_t=np.empty(3);delta=np.empty(3)
    for a in range(3):
        v=o[a]+d[a]*low
        cell[a]=min(dims[a]-1,max(0,math.floor(v) if d[a]>=0 else math.ceil(v)-1))
        step[a]=1 if d[a]>=0 else -1
        next_t[a]=((cell[a]+(1 if step[a]>0 else 0))-o[a])/d[a] if d[a] else 1e30
        delta[a]=1/abs(d[a]) if d[a] else 1e30
    skipped=0
    while low<high:
        x,y,z=cell
        stop=min(high,next_t[0],next_t[1],next_t[2])
        sid=at(blocks,valid,x,y,z)
        if sid and stop>low:
            flags=records[sid,0]; cross=(flags&8)!=0
            best=1e30;best_face=-1;best_sign=0.;best_color=np.zeros(4)
            for n in range(2 if cross else 1):
                face=0; cross_sign=0.
                if cross:
                    k=1 if n else -1
                    den=d[0]+k*d[2]
                    if abs(den)<1e-10:continue
                    hit=(n-(o[0]-x)-k*(o[2]-z))/den
                    cross_sign=1. if den<0 else -1.
                    bx=o[0]+d[0]*hit-x
                    if bx<.05 or bx>.95:continue
                else:
                    # Intersect all six planes of the voxel's partial-height box.
                    height=shape_height(blocks,valid,records,heights,sid,x,y,z)
                    entry,exit=-1e30,1e30
                    for axis in range(3):
                        origin=o[axis]-cell[axis]; extent=height if axis==1 else 1.
                        if d[axis]==0:
                            if origin<0 or origin>=extent:exit=-1e30
                            continue
                        t1=-origin/d[axis];t2=(extent-origin)/d[axis]
                        near=min(t1,t2);exit=min(exit,max(t1,t2))
                        if near>entry:entry=near;face=2*axis+(1 if d[axis]>0 else 0)
                    if entry>=exit:continue
                    hit=entry
                if hit<low-1e-8 or hit>=stop or hit<0 or hit>=best:continue
                bx=o[0]+d[0]*hit-x; by=o[1]+d[1]*hit-y; bz=o[2]+d[2]*hit-z
                if cross:
                    if by<0 or by>1:continue
                else:
                    axis=face//2
                    sign=1 if face%2==0 else -1
                    ox=x+(sign if axis==0 else 0);oy=y+(sign if axis==1 else 0);oz=z+(sign if axis==2 else 0)
                    neighbor=at(blocks,valid,ox,oy,oz)
                    if neighbor and not records[neighbor,0]&(1|2|8):
                        nh=shape_height(blocks,valid,records,heights,neighbor,ox,oy,oz)
                        if (face==3 and nh>=1.) or (face==2 and by>=1.-1e-12 and nh>0.) or (axis!=1 and by<nh):continue
                lod=min(4.,max(0.,math.log2(max(1.,16*cone*hit))))
                color=material(sid,face,bx,by,bz,x,z,lod,records,tiles,colors,lut,cross)
                if color[3]<=0 or (color[3]<.5 and not flags&2):
                    skipped+=1;continue
                best=hit;best_face=face if not cross else 6+n;best_sign=cross_sign;best_color=color
            if best_face>=0:return sid,best,best_face,best_sign,best_color,skipped
        if stop>=high:break
        exited=False
        for axis in range(3):
            if next_t[axis]<=stop+1e-11:
                cell[axis]+=step[axis];next_t[axis]+=delta[axis]
                if cell[axis]<0 or cell[axis]>=dims[axis]:exited=True
        if exited:break
        low=stop
    return 0,math.inf,-1,0.,np.zeros(4),skipped


@njit
def direction(x,y,w,h,scale,f,r,u):
    ray=f+((2*x-w)/h*scale)*r+((h-2*y)/h*scale)*u
    return ray / np.sqrt(np.sum(ray*ray))


@njit(parallel=True, cache=True)
def render(w,h,o,f,r,u,scale,constant_cone,blocks,valid,rec,heights,tiles,colors,lut):
    t=np.full((h,w),np.inf,np.float32)
    state=np.zeros((h,w),np.uint16); face=np.full((h,w),-1,np.int8)
    skipped=np.zeros((h,w),np.uint16); rgba=np.zeros((h,w,4),np.uint8)
    for y in prange(h):
        for x in range(w):
            d=direction(x+.5,y+.5,w,h,scale,f,r,u)
            if constant_cone:
                cone=2*scale/h
            else:
                a=direction(x+1.5,y+.5,w,h,scale,f,r,u)-d
                b=direction(x+.5,y+1.5,w,h,scale,f,r,u)-d
                cone=max(np.sqrt(np.sum(a*a)),np.sqrt(np.sum(b*b)))
            sid,hit,front,nsgn,c,skip=trace(o,d,cone,blocks,valid,rec,heights,tiles,colors,lut)
            skipped[y,x]=min(skip,65535)
            if not sid:continue
            t[y,x]=hit;state[y,x]=sid;face[y,x]=front
            shade=(.6,.6,1.,.5,.8,.8,.8-.2/math.sqrt(2),.8-.2/math.sqrt(2))[front]
            for i in range(3):
                v=c[i]
                s=12.92*v if v<=.0031308 else 1.055*v**(1/2.4)-.055
                rgba[y,x,i]=round(255*min(1.,max(0.,s*shade)))
            rgba[y,x,3]=round(255*min(1.,c[3])) if rec[sid,0]&2 else 255
    return t,state,face,skipped,rgba


def main():
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('scene',type=Path);ap.add_argument('surface',type=Path)
    ap.add_argument('camera',type=Path);ap.add_argument('output',type=Path)
    ap.add_argument('--constant-cone',action='store_true')
    args=ap.parse_args()
    cam=json.loads(args.camera.read_text()); words=np.fromfile(args.surface,dtype='<u4')
    if words[0]!=0x31534650 or words[1]!=words.size:raise ValueError('invalid surface file')
    records=words[words[11]:words[12]].reshape(-1,14)
    tiles=words[words[14]:words[17]].reshape(-1,341)
    with np.load(args.scene) as scene:
        palette=scene['palette'];blocks=scene['blocks']; valid=scene['valid']
        size=(blocks.shape[2],blocks.shape[0],blocks.shape[1])
        if tuple(words[4:7].view('<i4'))!=tuple(scene['origin']) or size!=tuple(words[7:10]) or len(palette)!=len(records):
            raise ValueError('scene and surface volume or palette mismatch')
        # Native snow layer height and material IDs are read from the saved states.
        heights=records[:,1].copy().view('<f4').astype(np.float64)
        for i,name in enumerate(palette):
            if name in ('minecraft:air','minecraft:cave_air','minecraft:void_air'):blocks[blocks==i]=0
            if name.startswith('minecraft:snow[layers='):
                heights[i]=int(name.split('=')[1][:-1])/8
        colors=np.stack([scene[k] for k in ('grass_tint','foliage_tint','water_tint')])
        o=np.array(cam['eye'],float)-scene['origin']
    f,r,u=(np.array(cam[key],float) for key in ('forward','right','up'))
    s=np.arange(256)/255.
    lut=np.where(s<=.04045,s/12.92,((s+.055)/1.055)**2.4)
    t,states,face,skip,rgba=render(cam['width'],cam['height'],o,f,r,u,math.tan(math.radians(cam['verticalFov'])/2),
                                  args.constant_cone,blocks,valid,records,heights,tiles,colors,lut)
    args.output.mkdir(parents=True,exist_ok=True)
    # Store exterior normals for both sides of the crossed planes.
    normals=np.zeros((*face.shape,3),np.float32)
    for side in range(6):
        normals[...,side//2][face==side]=1 if side%2==0 else -1
    for side,k in [(6,-1),(7,1)]:
        iy,ix=np.where(face==side)
        screen_x=(2*ix+1-cam['width'])/cam['height']*math.tan(math.radians(cam['verticalFov'])/2)
        screen_y=(cam['height']-2*iy-1)/cam['height']*math.tan(math.radians(cam['verticalFov'])/2)
        rays=f+screen_x[:,None]*r+screen_y[:,None]*u
        n=-np.sign(rays[:,0]+k*rays[:,2])/np.sqrt(2.)
        normals[iy,ix,0]=n; normals[iy,ix,2]=k*n
    np.savez_compressed(args.output/'reference.npz',t=t,state=states,face=face,normal=normals,alpha_skips=skip,rgba=rgba)
    alpha=rgba[:,:,3:4].astype(float)/255
    sky=np.array([.53,.68,.89])*255
    Image.fromarray(np.uint8(np.rint(rgba[:,:,:3]*alpha+sky*(1-alpha)))).save(args.output/'reference-sky.png')
    Image.fromarray(rgba).save(args.output/'reference.png')
    print(f'{args.output}: {np.isfinite(t).sum()} hits, {np.count_nonzero(skip)} rays saw rejected alpha')
if __name__=='__main__':
    main()
