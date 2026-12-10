"""Bake a saved voxel region and the local Minecraft client assets to a PFS1 sidecar."""
import argparse
import json
from pathlib import Path
from PIL import Image
import struct
import sys
import tempfile

import numpy as np

HERE = Path(__file__).resolve().parent
# The atlas and block-model tools share vanilla model inheritance, variant and face conventions.
PROTOTYPE = next((p for p in (HERE.parent, *(a/'prototype' for a in HERE.parents)) if (p/'atlas/bake_atlas.py').is_file()), HERE.parent)
sys.path.insert(0, str(PROTOTYPE / 'atlas'))
sys.path.insert(0, str(PROTOTYPE / 'block-model'))
from bake_atlas import Assets, FACES, NORMAL, GRASS_TINT, FOLIAGE_TINT, WATER_TINT, parse_state, rotate
from bake_geometry import model_instances

HEADER = 20
STATE_WORDS = 14
TILE_WORDS = 341
CUTOUT, WATER, APPROX, CROSS = 1, 2, 4, 8
AIR = {'air', 'cave_air', 'void_air'}
GRASS, FOLIAGE, WATERCOLOR, SPRUCE, BIRCH, MANGROVE = range(1, 7)


def rgb24(v):
    return int(v[0]) << 16 | int(v[1]) << 8 | int(v[2])


def linear(s):
    return np.where(s <= .04045, s / 12.92, ((s + .055) / 1.055) ** 2.4)


def srgb(c):
    return np.where(c <= .0031308, 12.92 * c, 1.055 * np.maximum(c, 0) ** (1/2.4) - .055)


def texel_pyramid(im):
    # Average premultiplied linear radiance and coverage before encoding each independent level.
    raw = np.asarray(im, dtype=np.float64) / 255.
    rgb, a = linear(raw[:, :, :3]), raw[:, :, 3:]
    p = np.concatenate((rgb * a, a), axis=2)
    result = []
    while True:
        a = p[:, :, 3:]
        rgb = np.divide(p[:, :, :3], a, out=np.zeros_like(p[:, :, :3]), where=a > 0)
        rgba = np.floor(np.clip(np.concatenate((srgb(rgb), a), axis=2), 0, 1)*255+.5).astype('u1')
        result.append(rgba.tobytes())
        if len(p) == 1:
            return b''.join(result)
        half = len(p)//2
        p = p.reshape(half, 2, half, 2, 4).mean(axis=(1, 3))


def tint_type(name):
    if name == 'spruce_leaves':
        return SPRUCE
    if name == 'birch_leaves':
        return BIRCH
    if name == 'mangrove_leaves':
        return MANGROVE
    if name.endswith('_leaves') or name == 'vine':
        return FOLIAGE
    return GRASS


class Materials:
    def __init__(self, assets):
        self.assets = assets
        self.tiles = [bytes(TILE_WORDS*4)]
        self.index = {bytes(16*16*4): 0}

    def face(self, im, tint=0):
        if im is None:
            return 0
        key = im.tobytes()
        index = self.index.get(key)
        if index is None:
            index = len(self.tiles)
            self.index[key] = index
            self.tiles.append(texel_pyramid(im))
        return index | (tint << 24)

    def bake(self, state):
        name, props = parse_state(state)
        name = name.rsplit(':', 1)[-1]
        flags, height, reason = 0, 1., 'cube'
        layers = [[] for _ in FACES]
        if name in AIR:
            return [0]*STATE_WORDS, 'air'

        if name == 'powder_snow':
            tile=self.face(self.assets.tex('block/powder_snow'))
            layers=[[tile] for _ in FACES]
            reason='opaque exterior of powder snow'
        elif name == 'leaf_litter':
            _,variants=model_instances(self.assets,state)
            image=Image.new('RGBA',(16,16))
            for variant in variants:
                tex,elems=self.assets.model(variant['model'])
                for e in elems:
                    f=e['faces']['up']
                    lo,hi=e['from'],e['to']
                    xy=tuple(map(int,(lo[0],lo[2],hi[0],hi[2])))
                    uv=tuple(map(int,f['uv']))
                    piece=self.assets.tex(self.assets.resolve(f['texture'],tex)).crop(uv)
                    layer=Image.new('RGBA',(16,16))
                    layer.paste(piece.resize((xy[2]-xy[0],xy[3]-xy[1]),Image.Resampling.NEAREST),xy[:2])
                    layer=self.assets.orient(layer,'up','up',0,variant.get('y',0),0,False)
                    image=Image.alpha_composite(image,layer)
            layers=[[0] for _ in FACES]
            layers[2]=[self.face(image,FOLIAGE)]
            layers[3]=[self.face(image.transpose(Image.Transpose.FLIP_TOP_BOTTOM),FOLIAGE)]
            flags=CUTOUT; height=.25/16
            reason='multipart ground decal, foliage tint approximates dry foliage'
        elif name in ('water', 'lava'):
            level = int(props.get('level', '0'))
            height = (8 - (level & 7))/9 if level < 8 else 8/9
            flags = WATER if name == 'water' else APPROX
            tile = self.face(self.assets.tex('block/'+name+'_still'), WATERCOLOR if name == 'water' else 0)
            layers = [[tile] for _ in FACES]
            reason = 'fluid, static horizontal surface'
        else:
            _, variants = model_instances(self.assets, state)
            particle = None
            approximations = set()
            # Weighted alternatives use the first appearance. State-dependent axes and snowy variants still apply.
            for variant in variants:
                tex, elems = self.assets.model(variant['model'])
                particle = self.assets.resolve(tex.get('particle'), tex) or particle
                for elem in elems:
                    lo, hi = elem['from'], elem['to']
                    faces = elem.get('faces', {})
                    is_cross = elem.get('rotation', {}).get('axis') == 'y' and (lo[0] == hi[0] or lo[2] == hi[2])
                    if is_cross:
                        flags |= CUTOUT | CROSS
                        f = next(iter(faces.values()), None)
                        if f:
                            t = self.face(self.assets.tex(self.assets.resolve(f.get('texture'), tex)),
                                          tint_type(name) if 'tintindex' in f else 0)
                            layers = [[t] for _ in FACES]
                        reason = 'cross, fixed block origin'
                        continue
                    if name == 'snow' and len(faces) == 1 and lo[0] > hi[0]:
                        continue  # inward, almost coplanar undersurface
                    if (elem.get('rotation') or lo != [0, 0, 0] or hi[0] != 16 or hi[2] != 16
                            or hi[1] <= 0 or hi[1] > 16):
                        approximations.add('partial or rotated element')
                        continue
                    height = hi[1]/16
                    if height < 1:
                        reason = 'snow layer' if name == 'snow' else 'full-width partial-height box'
                    for source, f in faces.items():
                        x, y = variant.get('x', 0), variant.get('y', 0)
                        target = next(k for k in FACES if NORMAL[k] == rotate(NORMAL[source], x, y))
                        im = self.assets.tex(self.assets.resolve(f.get('texture'), tex))
                        if im is None:
                            approximations.add('missing face sprite')
                            continue
                        # A snow side's explicitly cropped UVs coincide with world-unit block UVs (1-localY).
                        uv = f.get('uv')
                        if uv and uv != [0,0,16,16] and not (source not in ('up','down') and uv == [0,16-hi[1],16,16]):
                            approximations.add('noncanonical UV')
                        im = self.assets.orient(im, source, target, x, y, f.get('rotation', 0), variant.get('uvlock', False))
                        t = self.face(im, tint_type(name) if 'tintindex' in f else 0)
                        layers[FACES.index(target)].append(t)
            if not all(layers):
                approximations.add('missing complete faces, particle texture box')
                tex = self.assets.tex(particle) or self.assets.tex('block/'+name)
                if tex is None:
                    approximations.add('missing sprite, stone texture')
                    tex = self.assets.tex('block/stone')
                fallback = self.face(tex, tint_type(name) if name.endswith('_leaves') else 0)
                layers = [l or [fallback] for l in layers]
            if any(len(l)>2 for l in layers):
                approximations.add('more than two texture layers')
            if approximations:
                flags |= APPROX
                reason = 'approximate: '+', '.join(sorted(approximations))
            # Base alpha only; grass side overlay must not turn opaque base faces into cutouts.
            if any(np.frombuffer(self.tiles[l[0] & 0xffffff], dtype='u1')[3:1024:4].min()<255 for l in layers):
                flags |= CUTOUT
        words = [flags, struct.unpack('<I',struct.pack('<f',height))[0]]
        for l in layers:
            base, overlay = (l+[0,0])[:2]
            if overlay:
                # Retain only the base contribution visible through the overlay. Adding the
                # premultiplied layers now commutes with mip filtering and spatial biome tint.
                pixels=np.frombuffer(self.tiles[base & 0xffffff][:1024],dtype='u1').copy().reshape(16,16,4)
                coverage=np.frombuffer(self.tiles[overlay & 0xffffff][:1024],dtype='u1').reshape(16,16,4)[:,:,3]
                pixels[:,:,3]=(pixels[:,:,3].astype('u2')*(255-coverage)+127)//255
                base=self.face(Image.fromarray(pixels),base >> 24)
            words.extend((base,overlay))
        return words, reason


def column_data(blocks, valid):
    sy, sz, sx = blocks.shape
    offsets = np.zeros(sz*sx+1, dtype='<u4')
    bounds = np.zeros((sz,sx), dtype='<u4')
    runs = []
    count = 0
    for z in range(sz):
        row = blocks[:, z, :].T
        solid = row != 0
        nonempty = valid[z] & solid.any(axis=1)
        lo = np.argmax(solid, axis=1)
        hi = sy-np.argmax(solid[:, ::-1],axis=1)
        bounds[z] = (valid[z].astype('<u4') << 31) | np.where(nonempty,(hi<<16)|lo,0).astype('<u4')
        ends = np.ones_like(solid)
        ends[:, :-1] = row[:, :-1] != row[:, 1:]
        ends &= nonempty[:, None] & (np.arange(sy) >= lo[:,None]) & (np.arange(sy) < hi[:,None])
        x,y = np.nonzero(ends)
        runs.append((((y+1).astype('<u4')<<16) | row[x,y]).astype('<u4'))
        stop = count + np.cumsum(np.bincount(x,minlength=sx))
        offsets[z*sx+1:(z+1)*sx+1] = stop
        count = int(stop[-1])
    return offsets, bounds, np.concatenate(runs)


def bake(scene, client, output):
    with np.load(scene, allow_pickle=False) as data:
        blocks = data['blocks']
        names = [str(s) for s in data['palette']]
        valid = np.asarray(data['valid'], dtype=bool)
        origin = tuple(map(int,data['origin']))
        seed = int(data['seed'])
        sy, sz, sx = blocks.shape
        if len(origin)!=3 or (sz,sx)!=valid.shape or not 0<sy<32768 or not 0<len(names)<=65534:
            raise ValueError('invalid scene dimensions or palette')
        if blocks.min()<0 or blocks.max()>=len(names):
            raise ValueError('invalid state index')
        # PFS zero is air, including cave_air and void_air; the original state ID is preserved for solid/fluid blocks
        # whenever source ID zero was already an air state.
        if parse_state(names[0])[0].rsplit(':',1)[-1] not in AIR:
            names.insert(0,'minecraft:air')
            blocks=blocks.astype('<u2')+1
        for i, state in enumerate(names):
            if i and parse_state(state)[0].rsplit(':',1)[-1] in AIR:
                blocks[blocks==i]=0
        if 'minecraft:stone' not in names:
            names.append('minecraft:stone')
        fallback = names.index('minecraft:stone')
        # Colors are Minecraft 0xRRGGBB from the extractor. Per-column fallback is recorded explicitly.
        colors=[]
        missing_colors=[]
        for k, default in [('grass_tint', GRASS_TINT),('foliage_tint', FOLIAGE_TINT),('water_tint',WATER_TINT)]:
            if k in data:
                rgb=np.asarray(data[k], dtype='<u4')
                if rgb.shape!=(sz,sx):raise ValueError('bad '+k+' dimensions')
                rgb=rgb&0xffffff
            else:
                rgb=np.full((sz,sx),rgb24(default),dtype='<u4')
                missing_colors.append(k)
            colors.append(rgb.ravel())
        color_dict,color_ids=np.unique(np.stack(colors,axis=1),axis=0,return_inverse=True)
    assets=Assets(client)
    try:
        mats=Materials(assets);states=[];report={}
        for name in names:
            rec,reason=mats.bake(name)
            states.extend(rec);report[name]=reason
    finally:
        assets.z.close()
    offsets,bounds,runs=column_data(blocks,valid)
    state_base=HEADER
    col_base=state_base+len(states)
    run_base=col_base+len(offsets)+2*sz*sx
    tex_base=run_base+len(runs)
    color_base=tex_base+len(mats.tiles)*TILE_WORDS
    total=color_base+color_dict.size
    if total>=2**29:raise ValueError('PFS exceeds Java buffer limit')
    header=[0x31534650,total,seed&0xffffffff,(seed>>32)&0xffffffff,
            *[v&0xffffffff for v in origin],sx,sy,sz,len(names),state_base,col_base,
            run_base,tex_base,len(mats.tiles),fallback,color_base,len(color_dict),len(runs)]
    output.parent.mkdir(parents=True, exist_ok=True)
    # Replace only after all tables reach disk; a failed bake leaves the prior sidecar usable.
    with tempfile.NamedTemporaryFile(dir=output.parent,delete=False) as dest:
        staged=Path(dest.name)
    try:
        with staged.open('wb') as dest:
            for arr in (header,states,offsets,bounds,color_ids,runs):
                np.asarray(arr,dtype='<u4').tofile(dest)
            for tile in mats.tiles:dest.write(tile)
            np.asarray(color_dict,dtype='<u4').tofile(dest)
            if dest.tell()!=4*total:raise ValueError('PFS size mismatch')
        staged.replace(output)
    finally:
        staged.unlink(missing_ok=True)
    return {'format':'PFS1','seed':seed,'origin':origin,'size':[sx,sy,sz],'states':names,
            'models':report,'default_tints':missing_colors,'valid_columns':int(valid.sum()),
            'color_triplets':len(color_dict),'sprites':len(mats.tiles),'runs':len(runs),'bytes':total*4}


if __name__ == '__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('scene',type=Path);parser.add_argument('client',type=Path);parser.add_argument('output',type=Path)
    parser.add_argument('--report',type=Path)
    args=parser.parse_args()
    result=bake(args.scene,args.client,args.output)
    if args.report:
        args.report.write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n',encoding='utf-8')
    print(f"{result['valid_columns']} columns, {result['runs']} material runs, {result['bytes']} bytes")
