"""Use the captured full-resolution region as authoritative wherever it overlaps the wide surface."""
import argparse
import json
import os
from pathlib import Path
from tempfile import NamedTemporaryFile
import numpy as np


def reconcile(near,wide,traits):
    with np.load(near,allow_pickle=False) as data:
        blocks=data['blocks'];near_names=data['palette']; near_origin=data['origin']
        valid=data['valid'];near_biomes=data['biomes'];near_biome_palette=data['biome_palette']; near_seed=int(data['seed'])
        colors={k:data[k] for k in ['grass_tint','foliage_tint','water_tint']}
    with np.load(wide,allow_pickle=False) as data:
        result={k:data[k] for k in data}
    if near_seed!=int(result['seed']) or len(result['origin'])!=3:raise ValueError('world mismatch')
    native={}
    for line in traits.read_text().splitlines():
        key,flags,height=line.split('\t')
        native[key]=(int(flags),float(height))
    flags=np.asarray([native[s][0] for s in near_names],np.uint8)
    height=np.asarray([native[s][1] for s in near_names],np.float32)
    air=np.isin(near_names,['minecraft:air','minecraft:cave_air','minecraft:void_air'])
    block_names={str(s):i for i,s in enumerate(result['palette'])}
    new_ids=np.asarray([block_names.setdefault(str(s),len(block_names)) for s in near_names])
    if len(block_names)>65536:raise ValueError('too many states')
    result['palette']=np.asarray(list(block_names))
    biomes={str(s):i for i,s in enumerate(result['biome_palette'])}
    new_biomes=np.asarray([biomes.setdefault(str(s),len(biomes)) for s in near_biome_palette])
    result['biome_palette']=np.asarray(list(biomes))
    x0=int(near_origin[0]-result['origin'][0]);z0=int(near_origin[2]-result['origin'][2])
    dy=int(near_origin[1]);sy,sz,sx=blocks.shape; wz,wx=result['valid'].shape
    stats=dict(columns=0,changed_top_y=0,changed_top_state=0,changed_ground_state=0,max_top_delta=0,
               height_or_state_changes=0)
    # Per row memory is proportional to slice area, not the volume of the wide region.
    for z in range(max(0,-z0),min(sz,wz-z0)):
        nx=np.arange(max(0,-x0),min(sx,wx-x0)); nx=nx[valid[z,nx]];xx=nx+x0
        if len(nx)==0:continue
        col=blocks[:,z,:][:,nx]
        kinds=flags[col]
        if np.any(~(kinds==1).any(axis=0)):raise ValueError('missing support in near capture')
        top=sy-1-np.argmax(~air[col[::-1]],axis=0)
        i=np.arange(len(nx))
        floor=sy-1-np.argmax((kinds[::-1]==1),axis=0)
        above=np.minimum(floor+1,sy-1)
        floor=np.where((above>floor)&(kinds[above,i]==8),above,floor)
        top_states=col[top,i];ground_states=col[floor,i]
        tops=top.astype(np.float32)+dy+height[top_states]
        grounds=floor.astype(np.float32)+dy+height[ground_states]
        crown=(kinds==2)&(np.arange(sy)[:,None]>floor[None,:])
        leaf=np.where(np.any(crown,axis=0),np.argmax(crown,axis=0)+dy,320)
        at=(z+z0,xx)
        stats['columns']+=len(nx)
        hd=np.abs(result['top_y'][at]-tops);sd=result['top_state'][at]!=new_ids[top_states]
        stats['changed_top_y']+=int(np.count_nonzero(hd))
        stats['changed_top_state']+=int(sd.sum())
        stats['height_or_state_changes']+=int(np.count_nonzero((hd!=0)|sd))
        stats['changed_ground_state']+=int(np.count_nonzero(result['ground_state'][at]!=new_ids[ground_states]))
        stats['max_top_delta']=max(stats['max_top_delta'],float(hd.max()))
        for name,val in [('top_block_y',top+dy),('ground_block_y',floor+dy),('leaf_base_y',leaf),
                         ('top_y',tops),('ground_y',grounds),('top_state',new_ids[top_states]),('ground_state',new_ids[ground_states]),
                         ('valid',True),('biomes',new_biomes[near_biomes[z,nx]])]:
            result[name][at]=val
        for key in colors:result[key][at]=colors[key][z,nx]
    used=np.unique(np.r_[result['top_state'].ravel(),result['ground_state'].ravel(),0])
    packed=np.zeros(len(result['palette']),np.uint16)
    packed[used]=np.arange(len(used),dtype=np.uint16)
    result['palette']=result['palette'][used]
    for key in ('top_state','ground_state'):
        result[key]=packed[result[key]]
    return stats,result


def main():
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('near',type=Path);ap.add_argument('wide',type=Path);ap.add_argument('traits',type=Path);ap.add_argument('output',type=Path)
    args=ap.parse_args()
    stats,out=reconcile(args.near,args.wide,args.traits)
    args.output.parent.mkdir(parents=True,exist_ok=True)
    with NamedTemporaryFile(dir=args.output.parent,delete=False) as temp:
        np.savez_compressed(temp,**out)
    os.replace(temp.name,args.output)
    print(json.dumps(stats))
if __name__=='__main__':
    main()
