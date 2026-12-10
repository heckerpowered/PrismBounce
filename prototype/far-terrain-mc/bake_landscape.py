"""Bake native column surfaces into a two-layer PFL1 landscape with local client sprites."""
import argparse
import json
from pathlib import Path
import tempfile

import numpy as np

from bake_surface import Assets, Materials, STATE_WORDS, TILE_WORDS, linear, srgb

HEADER, CELL_WORDS = 20, 4


def encode(p):
    """Return one sRGBA8 word per premultiplied linear input sample."""
    a=p[...,3:]
    rgb=np.divide(p[...,:3], a, out=np.zeros_like(p[...,:3]), where=a>0)
    c=np.floor(255*np.clip(np.concatenate((srgb(rgb),a),axis=-1),0,1)+.5).astype('<u4')
    return c[...,0] | (c[...,1]<<8) | (c[...,2]<<16) | (c[...,3]<<24)


def material_averages(mats, states, biome_colors):
    # sRGBA sprite mip 4 already averages 256 original premultiplied texels.
    tiles=np.array([np.frombuffer(tile[-4:],dtype='u1') for tile in mats.tiles],dtype='f4')/255
    tiles[:,:3]=linear(tiles[:,:3])*tiles[:,3:]
    fixed=(0x619961,0x80a755,0x92c648)
    colors=np.column_stack((np.full(len(biome_colors),0xffffff),biome_colors,
                            np.broadcast_to(fixed,(len(biome_colors),3)))).astype('<u4')
    tints=linear(np.stack(((colors>>16)&255,(colors>>8)&255,colors&255),axis=-1)/255).astype('f4')
    lut=np.empty((len(states),len(colors),2,4),dtype='f4')
    for i,state in enumerate(states):
        sides=[]
        for face in (0,1,4,5,2):
            blended=np.zeros((len(colors),4),dtype='f4')
            for layer in state[2+face*2:4+face*2]:
                if not layer:continue
                c=tiles[layer&0xffffff]
                blended[:,:3]+=c[:3]*tints[:,layer>>24]
                blended[:,3]+=c[3]
            sides.append(blended)
        lut[i,:,0,:]=sides[-1]
        lut[i,:,1,:]=np.mean(sides[:-1],axis=0)
    return lut


def reduce_input(t, step):
    z,x=t.shape[:2]
    return t.reshape(z//step,step,x//step,step,*t.shape[2:]).sum(axis=(1,3))


def reduce2(t):
    # Round odd dimensions up to preserve the east and south edges.
    z,x=t.shape[:2]
    if z%2 or x%2:
        t=np.pad(t,[(0,z%2),(0,x%2),*[(0,0)]*(t.ndim-2)])
    return reduce_input(t,2)


def representative(ids, valid, step):
    # Select the true state of a majority of the covered samples. Ties use source order.
    z,x=ids.shape
    patches=ids.reshape(z//step,step,x//step,step).transpose(0,2,1,3).reshape(z//step,x//step,step*step)
    mask=valid.reshape(z//step,step,x//step,step).transpose(0,2,1,3).reshape(patches.shape)
    best=np.zeros(patches.shape[:2],dtype=ids.dtype);votes=np.zeros_like(best)
    for i in range(step*step):
        candidate=patches[:,:,i]
        n=np.sum((candidate[:,:,None]==patches)&mask,axis=2)
        replace=mask[:,:,i]&(n>votes)
        best[replace]=candidate[replace];votes[replace]=n[replace]
    return best


def bake(source,client,output,pitch,source_pitch=None,apron_blocks=0):
    with np.load(source,allow_pickle=False) as data:
        declared=int(data['source_pitch']) if 'source_pitch' in data else None
        if source_pitch is None:source_pitch=declared or 1
        if declared is not None and declared!=source_pitch:raise ValueError('source pitch disagrees with NPZ')
        if source_pitch<1 or source_pitch>4096 or source_pitch&(source_pitch-1):
            raise ValueError('source pitch must be a power of two up to 4096 blocks')
        if pitch is None:pitch=2 if source_pitch==1 else source_pitch
        if pitch%source_pitch or pitch//source_pitch not in (1,2,4):
            raise ValueError('output pitch must be 1, 2 or 4 source samples')
        step=pitch//source_pitch
        provenance=str(data['provenance']) if 'provenance' in data else (
                'sampled procedural surface estimate' if source_pitch>1 else 'saved full-resolution columns')
        estimated=source_pitch>1
        fraction=data['canopy_fraction'] if 'canopy_fraction' in data else None
        inferred_leaf=data['canopy_state'] if 'canopy_state' in data else None
        if (fraction is None)!=(inferred_leaf is None):
            raise ValueError('estimated canopy needs both canopy_fraction and canopy_state')
        valid=data['valid'].astype(bool)
        h,w=valid.shape
        if h%step or w%step:raise ValueError('input extent must be divisible by pitch')
        g,t=data['ground_y'],data['top_y']
        gi,ti=data['ground_state'],data['top_state']
        leaf_base=data['leaf_base_y'] if 'leaf_base_y' in data else None
        names=[str(s) for s in data['palette']]
        seed=int(data['seed']);origin=tuple(map(int,data['origin']))
        colors,biome=np.unique(np.stack([data[k].ravel()&0xffffff for k in
                ('grass_tint','foliage_tint','water_tint')],axis=1),axis=0,return_inverse=True)
    if apron_blocks<0 or apron_blocks%pitch!=0:
        raise ValueError('apron must be nonnegative and aligned to the output pitch')
    source_h,source_w=h,w
    native_input_origin=origin
    if apron_blocks:
        if estimated:raise ValueError('an extrapolated apron requires a native source landscape')
        n=apron_blocks//source_pitch
        def extend(a):return np.pad(a,((n,n),(n,n)),mode='edge')
        valid,g,t,gi,ti=map(extend,(valid,g,t,gi,ti))
        biome=extend(biome.reshape(h,w))
        if leaf_base is not None:leaf_base=extend(leaf_base)
        origin=(origin[0]-apron_blocks,origin[1],origin[2]-apron_blocks)
        h,w=valid.shape
    if origin[0]%source_pitch or origin[2]%source_pitch:
        raise ValueError('dataset origin is not aligned to the source grid')
    if fraction is not None and (not estimated or fraction.shape!=(h,w) or inferred_leaf.shape!=(h,w) or
            not np.isfinite(fraction).all() or fraction.min()<0 or fraction.max()>1 or
            inferred_leaf.min()<0 or inferred_leaf.max()>=len(names)):
        raise ValueError('invalid sparse canopy estimates')
    if len(colors)>65535 or len(names)>65536 or any(v.shape!=(h,w) for v in (g,t,gi,ti)):
        raise ValueError('PFL palette or dimensions exceed supported range')
    # Each saved column supplies the actual ground and, where present, its above-ground object.
    # Keep animated fluids as their actual first-frame sprites, without building water columns in the air.
    valid &= np.isfinite(g)&(gi!=0)
    canopy=valid&np.isfinite(t)&(ti!=0)&(t>g)&(ti!=gi)
    if leaf_base is not None:
        leaf_base=np.where(canopy & (leaf_base<320),leaf_base,t)
    else:
        leaf_base=t
    g=np.where(valid,g,0.);t=np.where(canopy,t,0.)
    if np.max(np.abs(g))>=512 or np.max(np.abs(t))>=512:
        raise ValueError('PFL1 requires world heights in [-512,512)')
    biome=biome.reshape(h,w).astype('<u4')
    assets=Assets(client)
    try:
        mats=Materials(assets); states=[];models={}
        for s in names:
            rec,reason=mats.bake(s);states.append(rec);models[s]=reason
    finally:assets.z.close()
    lut=material_averages(mats,states,colors)
    n=reduce_input(valid,step).astype('f4')
    trees=reduce_input(canopy,step).astype('f4')
    ng=np.maximum(n,1);nt=np.maximum(trees,1)
    ground_h=reduce_input(g,step)/ng
    top_h=np.where(trees>0,reduce_input(t,step)/nt,ground_h)
    gmat=representative(gi,valid,step).astype('<u4')
    tmat=representative(ti,canopy,step).astype('<u4')
    # Couple each representative state to a biome actually sampled with that state.
    # Independent majority votes could combine a forest block with an adjacent snow biome's tint.
    gsource=np.repeat(np.repeat(gmat,step,axis=0),step,axis=1)
    tsource=np.repeat(np.repeat(tmat,step,axis=0),step,axis=1)
    gbiome=representative(biome,valid&(gi==gsource),step)
    tbiome=representative(biome,canopy&(ti==tsource),step)
    cells=np.empty((*n.shape,CELL_WORDS),dtype='<u4')
    qg=np.rint(ground_h*64).astype('i4').astype('<u4')&65535
    qt=np.rint(top_h*64).astype('i4').astype('<u4')&65535
    cells[...,0]=qg|(qt<<16)
    cells[...,1]=gmat|(tmat<<16)
    cells[...,2]=gbiome|(tbiome<<16)
    # Bit 31 marks a fully observed patch. For partial input the renderer can defer to another source.
    cb=np.where(trees>0,reduce_input(np.where(canopy,leaf_base,0),step)/nt,ground_h)
    base=(np.rint(cb*64).astype('i4').astype('<u4')&65535)<<8
    source_flags=((1<<30) | ((source_pitch.bit_length()-1)<<25)) if estimated else 0
    cells[...,3]=((n==step*step).astype('<u4')<<31)|source_flags|base|np.rint(255*trees/ng).astype('<u4')

    if apron_blocks:
        margin=apron_blocks//pitch
        # Record the unobserved extension even when the replicated boundary state was valid.
        cells[:margin,:,3]|=np.uint32(1<<30);cells[-margin:,:,3]|=np.uint32(1<<30)
        cells[:,:margin,3]|=np.uint32(1<<30);cells[:,-margin:,3]|=np.uint32(1<<30)

    # Store true local material averages, separately for tops and sides. Higher levels merge areas
    # in linear space; canopy shade is conditional on foliage being present, never blended with sky.
    fields=[]
    for is_ground,ids,where in [(True,gi,valid),(False,ti,canopy)]:
        for face in (0,1):
            values=lut[ids,biome,face,:]
            if is_ground and fraction is not None:
                # An estimated forest density changes the filtered appearance alone. No canopy
                # position, height or visibility is assigned to these unsurveyed world cells.
                leaves=lut[inferred_leaf,biome,face,:]
                weight=fraction[...,None].astype('f4')
                values=values*(1.-leaves[...,3:]*weight)+leaves*weight
            fields.append(reduce_input(values*where[...,None],step))
    mips=[]
    while True:
        outputs=[]
        for i,f in enumerate(fields):
            weight=n if i<2 else trees
            avg=np.divide(f,weight[:,:,None],out=np.zeros_like(f),where=weight[:,:,None]>0)
            outputs.append(encode(avg))
        mips.append(np.stack(outputs,axis=-1).astype('<u4'))
        if n.shape==(1,1):break
        n=reduce2(n);trees=reduce2(trees);fields=[reduce2(f) for f in fields]

    nz,nx=cells.shape[:2]
    statebase=HEADER;tilebase=statebase+STATE_WORDS*len(states)
    colorbase=tilebase+TILE_WORDS*len(mats.tiles);cellbase=colorbase+colors.size
    # Every macro bounds 16x16 triangle intervals and the extra row/column of grid vertices.
    ranges=np.full(((nz+15)//16,(nx+15)//16),0x80007fff,dtype='<u4')
    for z in range(0,nz,16):
        for x in range(0,nx,16):
            box=cells[z:z+17,x:x+17]
            heights=box[:,:,0][(box[:,:,3]>>31)!=0]
            if heights.size:
                ground=(heights&65535).astype('u2').view('i2');canopy_h=(heights>>16).astype('i2')
                low=min(int(ground.min()),int(canopy_h.min()))
                high=max(int(ground.max()),int(canopy_h.max()))
                ranges[z//16,x//16]=(low&65535)|((high&65535)<<16)
    directory=cellbase+cells.size;after=directory+3*len(mips)+ranges.size
    dirs=[]
    for m in mips:
        dirs.extend((after,m.shape[1],m.shape[0]));after+=m.size
    if after>=2**29:raise ValueError('PFL exceeds TBO buffer range')
    header=(0x314c4650,after,seed&0xffffffff,(seed>>32)&0xffffffff,
        origin[0]&0xffffffff,origin[2]&0xffffffff,w*source_pitch,h*source_pitch,pitch,nx,nz,cellbase,statebase,
        len(states),tilebase,len(mats.tiles),colorbase,len(colors),directory,len(mips))
    output.parent.mkdir(parents=True,exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=output.parent,delete=False) as f:tmp=Path(f.name)
    try:
        with tmp.open('wb') as f:
            for v in (header,states):np.asarray(v,dtype='<u4').tofile(f)
            for tex in mats.tiles:f.write(tex)
            for v in (colors,cells,dirs,ranges,*mips):np.asarray(v,dtype='<u4').tofile(f)
            if f.tell()!=4*after:raise IOError('size mismatch')
        tmp.replace(output)
    finally:tmp.unlink(missing_ok=True)
    return {'format':'PFL1','seed':seed,'origin_xz':[origin[0],origin[2]],'span':[w*source_pitch,h*source_pitch],'pitch':pitch,
            'source_pitch':source_pitch,'provenance':provenance,'estimated':estimated,
            'apron_blocks':apron_blocks,'input_origin_xz':[native_input_origin[0],native_input_origin[2]],
            'input_span':[source_w*source_pitch,source_h*source_pitch],
            'input_samples':source_w*source_h,'extrapolated_samples':w*h-source_w*source_h,
            'estimated_canopy_color':fraction is not None,'valid_samples':int(valid.sum()),
            'above_ground_samples':int(canopy.sum()),'states':len(states),
            'tiles':len(mats.tiles),'mips':len(mips),'bytes':4*after,'models':models}


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('scene',type=Path);p.add_argument('client',type=Path);p.add_argument('output',type=Path)
    p.add_argument('--apron-blocks',type=int,default=0,help='extend the nearest native border sample outside the observed rectangle')
    p.add_argument('--pitch',type=int,help='output sample spacing in world blocks')
    p.add_argument('--source-pitch',type=int,help='input sample spacing in world blocks; matches NPZ source_pitch')
    p.add_argument('--report',type=Path)
    a=p.parse_args();stats=bake(a.scene,a.client,a.output,a.pitch,a.source_pitch,a.apron_blocks)
    if a.report:a.report.write_text(json.dumps(stats,ensure_ascii=False,indent=2)+'\n',encoding='utf8')
    print(f"{stats['valid_samples']} source samples at pitch {stats['source_pitch']} ({stats['provenance']}), {stats['bytes']} bytes")
