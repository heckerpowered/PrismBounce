"""Compare PFL triangle heights with saved-world column centers outside a PFS volume."""
import argparse
import hashlib
import json
import math
from pathlib import Path

import numpy as np


def digest(path):
    checksum = hashlib.sha256()
    with path.open('rb') as stream:
        while data := stream.read(1024*1024):
            checksum.update(data)
    return checksum.hexdigest()


def excluded_rectangle(path):
    with path.open('rb') as f:
        header = np.frombuffer(f.read(80), dtype='<i4')
    if len(header) != 20 or header[0] != 0x31534650:
        raise ValueError('expected a PFS1 file')
    x,z = int(header[4]),int(header[6])
    return [[x,x+int(header[7])],[z,z+int(header[9])]]


def signed_height(value):
    return (value & 65535).astype('<u2').view('<i2').astype('f8')/64.


def reconstruct(path, origin, shape, far=None):
    words = np.memmap(path, '<u4', mode='r')
    if int(words[0]) != 0x314c4650 or int(words[1]) != words.size:
        raise ValueError('expected a complete PFL1 file')
    pitch,nx,nz = map(int,words[8:11])
    ox,oz = map(int,words[4:6].view('<i4'))
    dx,dz = int(origin[0])-ox,int(origin[1])-oz
    if min(dx,dz)<0 or dx+shape[1]>int(words[6]) or dz+shape[0]>int(words[7]):
        raise ValueError('PFL must contain the native reference rectangle')
    if far is not None:
        from stitch_landscape import Grid,read,stitched_words
        words=stitched_words(Grid(words),read(far))
    cells = words[int(words[11]):int(words[18])].reshape(nz,nx,4)
    g = signed_height(cells[:,:,0])
    t = signed_height(cells[:,:,0]>>16)
    flags = cells[:,:,3]
    ground = np.empty(shape, dtype='f8')
    top = np.empty_like(ground)
    coverage = np.empty(shape,dtype='u1')
    supported = np.empty(shape,dtype=bool)
    # A grid vertex lies at (index+.5)*pitch; an original column center lies at block+.5.
    x = dx+np.arange(shape[1])+.5
    fx = x/pitch-.5
    i = np.floor(fx).astype('i4')
    u = fx-i
    for z0 in range(0,shape[0],128):
        rows = slice(z0,min(z0+128,shape[0]))
        z = (dz+np.arange(rows.start,rows.stop)+.5)[:,None]
        fz = z/pitch-.5
        j = np.floor(fz).astype('i4')
        v = fz-j
        corners = [(np.clip(j+dz,0,nz-1),np.clip(i+dx,0,nx-1)) for dx,dz in ((0,0),(1,0),(0,1),(1,1))]
        def plane(height):
            a,b,c,d = (height[idx] for idx in corners)
            return np.where(u+v<1, a+(b-a)*u+(c-a)*v, d+(d-c)*(u-1)+(d-b)*(v-1))
        ground[rows] = plane(g)
        cell = (np.floor(z/pitch).astype('i4'),np.floor(x/pitch).astype('i4'))
        if np.any(flags[cell] & (1<<30)):
            raise ValueError('an inferred or extrapolated column lies inside the native reference')
        coverage[rows] = flags[cell] & 255
        canopy = (coverage[rows]>0) & (t[cell]>g[cell])
        # A vertical ray from above hits the higher eligible triangle first.
        top[rows] = np.where(canopy,np.maximum(ground[rows],plane(t)),ground[rows])
        supported[rows] = np.logical_and.reduce([flags[idx]>>31 != 0 for idx in corners])
    return pitch,ground,top,coverage,supported


def compare(args):
    with np.load(args.reference,allow_pickle=False) as data:
        if 'source_pitch' in data and int(data['source_pitch'])!=1:
            raise ValueError('reference must contain original, unit-spaced saved columns')
        ref = data['top_y']
        truth_ground = data['ground_y']
        valid = data['valid']
        states = data['top_state']
        palette = data['palette']
        x0,_,z0 = map(int,data['origin'])
        seed = int(data['seed'])
    pitch,ground,top,coverage,supported = reconstruct(args.pfl,(x0,z0),ref.shape,args.far)
    [[xmin,xmax],[zmin,zmax]] = excluded_rectangle(args.exact_surface)
    x = x0+np.arange(ref.shape[1])+.5
    z = (z0+np.arange(ref.shape[0])+.5)[:,None]
    eye = json.loads(args.camera.read_text())['eye']
    radius = np.hypot(x-eye[0],z-eye[2])
    mask = valid & supported & ~((x>=xmin)&(x<xmax)&(z>=zmin)&(z<zmax))
    err = np.abs(top-ref)
    ground_err = np.abs(ground-truth_ground)
    focal = (args.height/2)/math.tan(math.radians(args.fov/2))
    def stats(selection):
        values = err[selection]
        if not len(values):
            return {'columns':0}
        p95 = float(np.quantile(values,.95))
        maximum = float(values.max())
        r,c = np.unravel_index(np.argmax(np.where(selection,err,-1)),ref.shape)
        return {'columns':len(values),'mean_abs_blocks':float(values.mean()),'p50_abs_blocks':float(np.median(values)),
                'p95_abs_blocks':p95,'max_abs_blocks':maximum,
                'ground_only_p95_abs_blocks':float(np.quantile(ground_err[selection],.95)),
                'constant_forward_depth_projection_px':{str(d):{'p95':focal*p95/d,'max':focal*maximum/d,
                    'columns_above_half_px':int(np.count_nonzero(values>.5*d/focal)),
                    'columns_above_one_px':int(np.count_nonzero(values>d/focal))} for d in args.depths},
                'max_witness':{'world_xz_at_column_center':[float(x[c]),float(z[r,0])],
                    'true_top_y':float(ref[r,c]),'reconstructed_y':float(top[r,c]),
                    'skin':str(palette[states[r,c]]),'cover':int(coverage[r,c])/255}}
    bins=[]
    edges=[*args.bins,float('inf')]
    for lo,hi in zip(edges,edges[1:]):
        row=stats(mask&(radius>=lo)&(radius<hi))
        if math.isinf(hi) and not row['columns']:continue
        row.update(radius_min=lo,radius_max_exclusive=hi if math.isfinite(hi) else None)
        bins.append(row)
    assert sum(row['columns'] for row in bins)==mask.sum()
    return {'scope':'All valid saved column centers outside the exact PFS rectangle, including offscreen and occluded sites.',
            'seed':seed,'input_sha256':digest(args.reference),'pfl_sha256':digest(args.pfl),'pitch':pitch,
            'stitched_with_far_sha256':digest(args.far) if args.far is not None else None,
            'camera_xz':[eye[0],eye[2]],'excluded_exact_xz_half_open':[[xmin,xmax],[zmin,zmax]],
            'height_metric':'PFL vertices sit at patch centers. Clamp border samples, split on u+v=1, and use the GLSL barycentric triangles. Accept the canopy when the hit patch has positive cover and a top sample above its ground. Take the first eligible surface along an overhead vertical ray. Compare to native top_y, including snow/fluid face heights.',
            'projection':'Fixed horizontal optical axis with matched x,z. Set the forward depth of both points to D, giving absolute vertical pixel displacement focal*abs(delta world Y)/D. This does not test the actual pitched-camera silhouette, coverage, textures, disocclusions, shading or whole-frame radiance.',
            'height_px':args.height,'vertical_fov_degrees':args.fov,'focal_px':focal,'outside_exact':stats(mask),'radial_bins':bins}


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    for name in ('reference','pfl','exact-surface','camera','out'):
        parser.add_argument('--'+name,type=Path,required=True)
    parser.add_argument('--far',type=Path,help='apply the actual upload-time edge morph before measuring')
    parser.add_argument('--height',type=int,default=1440)
    parser.add_argument('--fov',type=float,default=60)
    parser.add_argument('--depths',type=int,nargs='+',default=[8192,100000])
    parser.add_argument('--bins',type=int,nargs='+',default=[0,256,384,512,768,1024,1536])
    args=parser.parse_args()
    if args.height<=0 or not 0<args.fov<180 or min(args.depths)<=0 or args.bins[0]!=0 or sorted(set(args.bins))!=args.bins:
        parser.error('expected positive height/depths, FOV in (0,180), increasing bin edges starting at zero')
    result=compare(args)
    args.out.parent.mkdir(parents=True,exist_ok=True)
    args.out.write_text(json.dumps(result,indent=2)+'\n',encoding='utf-8')
    print(json.dumps(result['outside_exact']))
