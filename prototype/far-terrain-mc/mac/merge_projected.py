"""Coalesce coplanar primitives in a fixed-view PXV1 terrain capture."""
import argparse
from collections import defaultdict
import json
from pathlib import Path
import struct

import numpy as np

from projected_faces import VERTEX, SAMPLE_SUFFIXES, origin, write_archive, archive_digest
from translucent_peel import RANGE, VIEW, in_band, load_view

CORNERS = np.array([[0,0],[1,0],[1,1],[0,1]])
QUAD = np.array([0,1,2,2,3,0])
SCALE = 64


class Camera:
    def __init__(self, view):
        self.eye = np.array(view[:3])
        self.size = np.array(view[6:8])
        rotation = np.array(view[8:24]).reshape(4,4).T[:3,:3]
        p = np.array(view[24:40]).reshape(4,4).T
        self.project = np.stack((rotation[0]*p[0,0], -rotation[1]*p[1,1], -rotation[2]))

    def screen(self, world):
        clip = (world-self.eye) @ self.project.T
        if np.any(clip[...,2] <= 0):
            raise ValueError('Patch crosses the camera plane')
        return (1+clip[...,:2]/clip[...,2:])*self.size/2


def faces(row):
    _, layer, count, width, verts, index = row
    if layer == 2:
        return verts.reshape(-1,4)
    if width:
        return verts[np.frombuffer(index,'<u'+str(width)).reshape(-1,3)]
    return verts.reshape(-1,4)[:,QUAD].reshape(-1,3)


def sample_mask(xy, samples):
    # Winding independent. Used for choosing among shapes, never for acceptance.
    edges = np.roll(xy,-1,axis=-2)-xy
    dx = samples[:,0]-xy[...,0,None]
    dy = samples[:,1]-xy[...,1,None]
    side = edges[...,0,None]*dy-edges[...,1,None]*dx
    return ((side.min(axis=-2)>=0)|(side.max(axis=-2)<=0)).any(axis=0)


def replacement(group, axis, start, layer, camera, image_driven=False):
    pos = group['pos'].astype(float)
    axes = [(axis+1)%3,(axis+2)%3]
    flat = pos[:,:,axes]
    low, high = flat.min(axis=(0,1)), flat.max(axis=(0,1))
    corners = np.repeat(pos[:1,:1,:].reshape(1,3),4,axis=0)
    corners[:,axes] = low+CORNERS*(high-low)
    xy = camera.screen(corners+start)
    # One outward-rounded box contains every old and new projected vertex.
    bounds = np.r_[np.floor(xy.min(axis=0)*SCALE)-1,np.ceil(xy.max(axis=0)*SCALE)+1].astype(int)
    span = bounds[2:]-bounds[:2]
    if not image_driven and span@span >= SCALE*SCALE:
        return None
    q = group[0]
    f = flat[0]
    vec = f[1:3]-f[0]
    winding = np.sign(vec[0,0]*vec[1,1]-vec[0,1]*vec[1,0])
    order = np.arange(4) if winding>0 else np.array([0,3,2,1])
    # Match this face's atlas orientation across the patch. The sampler stays
    # within the original tile. GPU color/depth comparison selects admissible fits.
    representative = (f-f.min(axis=0))/np.ptp(f,axis=0)
    basis = np.column_stack((representative[:3],np.ones(3)))
    uv = np.column_stack((CORNERS,np.ones(4))) @ np.linalg.solve(basis,q['uv'][:3])
    nearest = ((CORNERS[:,None]-representative)**2).sum(axis=2).argmin(axis=1)
    out = q[nearest].copy()
    out['pos'] = corners
    out['uv'] = uv.clip(q['uv'].min(axis=0),q['uv'].max(axis=0))
    if layer != 2:
        a,b,c,d = bounds/SCALE
        ix,iy = np.meshgrid(np.arange(np.floor(a*8),np.ceil(c*8)+1,dtype=int),np.arange(np.floor(b*8),np.ceil(d*8)+1,dtype=int))
        select = ((ix%2==1)&(iy%2==1))|((ix%8==4)&(iy%8==4))
        samples = np.column_stack((ix[select],iy[select]))/8
        source = sample_mask(camera.screen(pos+start),samples)
        options = [np.delete(order,i) for i in range(4)]
        if len(group)>2:
            options.append(order)
        def cost(ids):
            hit = sample_mask(xy[None,ids,:],samples)
            return (np.count_nonzero(hit!=source),len(ids))
        order = min(options,key=cost)
    return out[order],bounds


def propose_row(row, camera, image_driven=False):
    key,layer = row[:2]
    start = np.array(origin(key))
    data = faces(row)
    pos = data['pos']
    zero = np.ptp(pos,axis=1)==0
    valid = zero.sum(axis=1)==1
    axis = zero.argmax(axis=1)
    normal = np.cross(pos[:,1]-pos[:,0],pos[:,2]-pos[:,0])
    sign = np.sign(normal[np.arange(len(data)),axis])
    group_by_face = defaultdict(list)
    umin,umax = data['uv'].min(axis=1),data['uv'].max(axis=1)
    if not image_driven:
        centers = camera.screen(pos.mean(axis=1,dtype=float)+start)
    for i in np.flatnonzero(valid & (sign!=0)):
        a = axis[i]
        group_by_face[(a,sign[i],pos[i,0,a],*umin[i],*umax[i])].append(int(i))
    for (a,*_), entries in group_by_face.items():
        if image_driven:
            if len(entries) >= 2:
                verts,bounds = replacement(data[entries],a,start,layer,camera,image_driven=True)
                yield dict(members=entries,vertex=verts.tobytes().hex(),bounds=bounds.tolist())
            continue
        pending = set(entries)
        for i in entries:
            if i not in pending:
                continue
            pending.remove(i)
            neighbours = [j for j in entries if j in pending and np.max(abs(centers[j]-centers[i]))<1]
            picked = [i]
            fit = None
            for j in sorted(neighbours,key=lambda j: (sum((centers[i]-centers[j])**2),j)):
                trial = replacement(data[picked+[j]],a,start,layer,camera)
                if trial is not None:
                    picked.append(j)
                    fit = trial
                    pending.remove(j)
            if fit is not None:
                verts,bounds = fit
                yield dict(members=picked,vertex=verts.tobytes().hex(),bounds=bounds.tolist())


def propose(args):
    _,_,dist,view,rows = load_view(args.source)
    camera = Camera(view)
    patches = []
    for r,row in enumerate(rows):
        key,layer = row[:2]
        if not in_band(key,view,args.minimum):
            continue
        for candidate in propose_row(row,camera,args.image_driven):
            patches.append(dict(row=r,layer=layer,**candidate))
    if not patches:
        raise ValueError('No candidate patches at this view and cutoff')
    if len(patches)>=0x800000:
        raise ValueError('Too many groups for the diagnostic ID buffer')
    plan = dict(source=archive_digest(args.source).hex(),distance=dist,minimum=args.minimum,size=view[6:8],patches=patches)
    if args.image_driven:
        plan['selection'] = 'appearance'
    with args.plan.open('x') as stream:
        json.dump(plan,stream,separators=(',',':'))
    print('Candidates by layer',np.bincount([p['layer'] for p in patches],minlength=3),flush=True)


def camera_at(frame):
    camera = json.loads(Path(str(frame)+'-camera.json').read_text())
    return VIEW.pack(*camera['eye'],camera['yaw'],camera['pitch'],camera['verticalFov'],camera['width'],camera['height'],*camera['rotation'],*camera['projection'])


def mismatch(prefix, view, colour_only):
    width,height = view[6:8]
    all_bad = [set(),set()]
    for i,suffix in enumerate(SAMPLE_SUFFIXES):
        if camera_at(str(prefix)+suffix)!=VIEW.pack(*view):
            raise ValueError('Mismatched camera at '+str(prefix)+suffix)
        offset = np.array([4,4]) if i==0 else 1+2*np.array([(i-1)%4,(i-1)//4])
        for stage,code in [('OPAQUE',0),('TRANSLUCENT',1)]:
            changed = np.zeros((height,width),bool)
            for ext in (('rgba',) if colour_only else ('rgba','f32')):
                a,b = [np.fromfile(str(prefix)+suffix+'-'+stage+'-'+label+'.'+ext,'<u4').reshape(height,width)[::-1] for label in ('original','proxy')]
                changed |= a!=b
            y,x = np.nonzero(changed)
            all_bad[code].update(zip(8*x+offset[0],8*y+offset[1]))
    return all_bad


def touches(bounds, bad):
    # Expand by 1/8 pixel for raster subpixel rounding before lookup.
    x0,y0,x1,y1 = bounds
    return any((x,y) in bad for x in range((x0-8)//8,(x1+8)//8+1) for y in range((y0-8)//8,(y1+8)//8+1))


def rebuild(row, edits, tag=None):
    key,layer = row[:2]
    primitives = faces(row)
    keep = np.ones(len(primitives),bool)
    replacements = {}
    for edit in edits:
        ids = edit['members']
        if not keep[ids].all():
            raise ValueError('Overlapping edits')
        keep[ids] = False
        if tag == 'original':
            for i in ids:
                replacements[i] = primitives[i].copy()
                mark(replacements[i],edit['id'])
        else:
            replacements[ids[0]] = np.frombuffer(bytes.fromhex(edit['vertex']),VERTEX).copy()
            if tag:
                mark(replacements[ids[0]],edit['id'])
    batches = []
    for i,original in enumerate(primitives):
        if keep[i]:
            if tag:
                original = original.copy()
                mark(original,0)
            batches.append(original)
        elif i in replacements:
            verts = replacements[i]
            batches.append(verts[QUAD] if len(verts)==4 and layer!=2 else verts)
    vertices = np.concatenate(batches)
    if layer==2:
        index = (4*np.arange(len(vertices)//4)[:,None]+QUAD).reshape(-1)
    else:
        # Keep exact vertex bytes. No UV, colour or depth quantization on export.
        index = np.arange(len(vertices))
    width = 2 if len(vertices)<=65536 else 4
    return key,layer,len(index),width,vertices,index.astype('<u'+str(width)).tobytes()


def mark(verts, patch_id):
    verts['colour'] = (verts['colour'] & np.uint32(0xff000000)) | np.uint32(0x800000 | patch_id)


def bake(args):
    wrapper,header,dist,view,rows = load_view(args.source)
    plan = json.loads(args.plan.read_text())
    if plan['source'] != archive_digest(args.source).hex():
        raise ValueError('Plan does not match source')
    if args.output.suffix!='.pxv' or any(args.output.with_suffix(s).exists() for s in ('.pxv','.pxm','.json')):
        raise ValueError('Choose a new .pxv output path')
    bad = [set(),set()]
    for prefix in args.reject:
        new = mismatch(prefix,view,args.colour_only)
        for a,b in zip(bad,new):
            a.update(b)
    by_row = defaultdict(list)
    accepted = []
    rejected = set(json.loads(args.exclude.read_text())) if args.exclude else set()
    for i,p in enumerate(plan['patches']):
        p['id'] = i+1
        if i in rejected:
            continue
        # Opaque failures can propagate to the translucent stage. Conservative
        # exclusion on the final stage also handles sorting and overlapping layers.
        if touches(p['bounds'],bad[1]) or (p['layer']!=2 and touches(p['bounds'],bad[0])):
            continue
        by_row[p['row']].append(p)
        accepted.append(i)
    before = np.zeros(3,dtype=int)
    after = np.zeros(3,dtype=int)
    table,vertices,indices = bytearray(),bytearray(),bytearray()
    for n,row in enumerate(rows):
        if in_band(row[0],view,plan['minimum']):
            before[row[1]] += row[2]//3
        if n in by_row:
            row = rebuild(row,by_row[n],args.tag)
        elif args.tag:
            key,layer,count,width,data,ix = row
            data = data.copy()
            mark(data,0)
            row = key,layer,count,width,data,ix
        key,layer,count,width,data,ix = row
        if in_band(key,view,plan['minimum']):
            after[layer] += count//3
        indices.extend(bytes(-len(indices)%4))
        table.extend(RANGE.pack(key,layer,count,width,len(vertices),len(indices),len(data)))
        vertices.extend(data.tobytes())
        indices.extend(ix)
    sections = [header,struct.pack('>ii',dist,len(rows)),table,struct.pack('>I',len(vertices)),vertices,struct.pack('>I',len(indices)),indices]
    write_archive(args.output.with_suffix('.pxm'),sections)
    write_archive(args.output,[wrapper,*sections])
    max_squared = max((sum((p['bounds'][j+2]-p['bounds'][j])**2 for j in (0,1)) for p in (plan['patches'][i] for i in accepted)),default=0)
    report = dict(before=before.tolist(),after=after.tolist(),accepted=len(accepted),proposed=len(plan['patches']),max_squared_over_4096=max_squared,upper_bound_pixels=np.sqrt(max_squared)/SCALE)
    args.output.with_suffix('.json').write_text(json.dumps(dict(**report,ids=accepted)))
    print(report,flush=True)


if __name__=='__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command',required=True)
    for command in ['propose','bake']:
        p = sub.add_parser(command)
        p.add_argument('source',type=Path)
        p.add_argument('plan',type=Path)
        if command=='propose':
            p.add_argument('--minimum',type=float,default=1536)
            p.add_argument('--image-driven',action='store_true',help='Propose whole coplanar sprite groups regardless of projected extent for image-based acceptance')
        else:
            p.add_argument('output',type=Path)
            p.add_argument('--reject',nargs='*',type=Path,default=[])
            p.add_argument('--exclude',type=Path)
            p.add_argument('--colour-only',action='store_true',help='Use only RGBA8 when consuming rejection captures')
            p.add_argument('--tag',choices=['original','proxy'])
    args = parser.parse_args()
    (propose if args.command=='propose' else bake)(args)
