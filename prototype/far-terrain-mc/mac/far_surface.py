"""Estimate block materials at pre-existing PFT columns using real 26.3 climate and decorated-area statistics."""
from pathlib import Path
import argparse
from tempfile import NamedTemporaryFile
import os
import struct
import numpy as np

CLIMATE=np.dtype([('y','>i2'),('biomes','>u2'),('temperature','>f4'),('precipitation','u1'),('grass_tint','>u4'),('foliage_tint','>u4'),('water_tint','>u4')])


def nominal(biome, snow, slope):
    if 'badlands' in biome:return 'terracotta'
    if biome in {'desert','beach','snowy_beach'} or 'warm_ocean' in biome:return 'sand'
    if 'ocean' in biome or 'river' in biome:return 'gravel'
    if biome in {'stony_peaks','stony_shore','windswept_gravelly_hills'}:return 'stone' if slope>.4 else 'gravel'
    if biome in {'grove','jagged_peaks','frozen_peaks','snowy_slopes','snowy_plains','ice_spikes','snowy_taiga'}:
        return 'stone' if slope>1.4 else 'snow[layers=1]'
    if biome=='mushroom_fields':return 'mycelium[snowy=false]'
    if biome=='mangrove_swamp':return 'mud'
    if biome.startswith('old_growth_'):return 'podzol[snowy=false]'
    if snow and slope<.65:return 'snow[layers=1]'
    return 'stone' if slope>=1.35 else 'grass_block[snowy=false]'


def average_slope(height,pitch=1):
    dz,dx=np.gradient(height.astype(np.float32),float(pitch))
    return np.hypot(dx,dz)


def estimated_sea_surface(biomes, palette, top_block_y, valid, sea_level):
    below_sea = valid & (top_block_y < sea_level - 1)
    seeds = np.array(['ocean' in s or 'river' in s for s in palette])[biomes] & below_sea
    water = seeds.copy()
    # At this footprint only cardinal neighbors share an edge. Each iteration
    # crosses an edge only where both sampled density tops are below sea level.
    while True:
        expanded = water.copy()
        expanded[1:] |= water[:-1]
        expanded[:-1] |= water[1:]
        expanded[:, 1:] |= water[:, :-1]
        expanded[:, :-1] |= water[:, 1:]
        expanded &= below_sea
        if np.array_equal(expanded, water):
            return water, seeds
        water = expanded


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    for k in ['pft','climate_dir','reference','output']:parser.add_argument(k,type=Path)
    args=parser.parse_args()
    with args.pft.open('rb') as source:
        magic,seed,x0,z0,pitch,n,min_y,height=struct.unpack('<4sq6i',source.read(36))
    if magic!=b'PFT1' or height!=384 or min_y!=-64:raise ValueError('expected PFT1 Overworld')
    c=np.fromfile(args.climate_dir/'climate.bin',CLIMATE).reshape(n,n)
    table=[line.split('\t') for line in (args.climate_dir/'biomes.tsv').read_text().splitlines()]
    bnames=np.asarray([p[0] for p in table]); climate_b=c['biomes'].astype(np.uint16)
    names={'minecraft:air':0}
    def identifier(s):
        s=s if ':' in s else 'minecraft:'+s
        return names.setdefault(s,len(names))
    by=c['y'].astype(np.int16);sy=by.astype(np.float32)+1;valid=by>=min_y
    # Gradient at a 32-block footprint, using PFT natural-density heights on the target grid.
    slope=average_slope(sy,pitch); bands=(.3,.7,1.35)
    key_bin=np.digitize(slope,bands);elev=np.floor_divide(by,24);rain=c['precipitation']
    ground=np.zeros((n,n),np.uint16); canopy=np.zeros_like(ground); coverage=np.zeros((n,n),np.float32)
    provenance=np.zeros_like(ground,np.uint8)
    snow_id=identifier('snow[layers=1]'); water_id=identifier('water[level=0]')
    for i,bfull in enumerate(bnames):
        mask=(climate_b==i)&valid;b=bfull.split(':',1)[1]
        for k,rep in enumerate((.1,.5,.9,1.5)):
            for snowy in (False,True):
                use=mask&(key_bin==k)&((rain==2)==snowy)
                ground[use]=identifier(nominal(b,snowy,rep))
    with np.load(args.reference) as ref:
        if int(ref['seed'])!=seed:raise ValueError('reference seed mismatch')
        rp=ref['palette']; rb=ref['biome_palette'];rc=ref['biomes']; g=ref['ground_state'];t=ref['top_state']
        gy=ref['ground_y']; ty=ref['top_y'];lv=ref['leaf_base_y'];rr=ref['valid']
        # Compare statistics at the same geometric footprint as the target grid.
        p=pitch
        zp,xp=np.pad(gy,((p//2,p//2),(0,0)),mode='edge'),np.pad(gy,((0,0),(p//2,p//2)),mode='edge')
        rslope=np.hypot((zp[p:]-zp[:-p])/p,(xp[:,p:]-xp[:,:-p])/p)
        rband=np.digitize(rslope,bands);rheight=np.floor_divide(gy.astype(np.int16),24)
        isleaf=np.array(['_leaves[' in str(s) for s in rp])
        all_leaves=(lv<320)&(ty-gy>=2)
        name_by_class=[s.split('[')[0].split(':')[1] for s in rp]
        # Ignore decoration, underground exposures and fluid observations as voting materials.
        ground_classes=['grass_block[snowy=false]','dirt','coarse_dirt','podzol[snowy=false]','sand',
                        'gravel','stone','packed_ice','blue_ice','snow[layers=1]','snow_block','powder_snow',
                        'moss_block','mud','terracotta','red_sand','mycelium[snowy=false]','calcite','muddy_mangrove_roots[axis=y]']
        known={s.split('[')[0]:identifier(s) for s in ground_classes}
        class_ground=np.array([known.get(s,0) for s in name_by_class],np.uint16)[g]
        leaf_tex=np.array([identifier(s+'[distance=7,persistent=false,waterlogged=false]') if isleaf[j] else 0 for j,s in enumerate(name_by_class)],np.uint16)[t]
        # Regional cells vote in three stages. More specific well-supported bins override their parent.
        for i,biome in enumerate(rb):
            ii=np.flatnonzero(bnames==biome)
            if len(ii)!=1:continue
            src=(rc==i)&rr;target=(climate_b==ii[0])&valid
            if not target.any():continue
            def assign(src,target):
                count=int(src.sum())
                if count<128 or not target.any():return
                a=class_ground[src];a=a[a!=0]
                if a.size>=128:
                    ground[target]=np.bincount(a).argmax()
                    provenance[target]=1
                leafy=all_leaves[src]
                ls=leaf_tex[src];ls=ls[ls!=0]
                if ls.size:
                    coverage[target]=leafy.sum()/count
                    canopy[target]=np.bincount(ls).argmax()
            assign(src,target)
            for k in range(len(bands)+1):
                sq=src&(rband==k);tq=target&(key_bin==k)
                assign(sq,tq)
                for q in np.unique(rheight[sq]):assign(sq&(rheight==q),tq&(elev==q))
    # Default Overworld at sea level 63; disconnected lakes and aquifers need additional data.
    sea_mask,sea_seeds=estimated_sea_surface(climate_b,bnames,by,valid,63)
    ground[sea_mask]=water_id;coverage[sea_mask]=0;canopy[sea_mask]=0
    y=sy.copy();base=by.copy()
    snowy=(ground==snow_id)&valid;y[snowy]+=.125;base[snowy]+=1
    y[sea_mask]=62+8/9;base[sea_mask]=62
    coverage[~valid]=0;ground[~valid]=0
    data=dict(origin=np.array([x0,min_y,z0]),seed=np.int64(seed),version=np.asarray('26.3'),source_pitch=np.int32(pitch),
              provenance=np.asarray('procedural biome/surface approximation on PFT samples; no feature or aquifer generation'),
              valid=valid,top_y=y,ground_y=y,top_block_y=base,ground_block_y=base,top_state=ground,ground_state=ground,
              palette=np.asarray(list(names)),leaf_base_y=np.full((n,n),320,np.int16),canopy_fraction=coverage,canopy_state=canopy,
              density_top_block_y=by,biomes=climate_b,biome_palette=bnames,temperature=c['temperature'].astype('f4'),
              base_temperature=np.array([float(p[1]) for p in table],np.float32)[climate_b],downfall=np.array([float(p[2]) for p in table],np.float32)[climate_b],
              precipitation=rain,estimated_water=sea_mask,water_seed=sea_seeds,empirical_ground=provenance)
    for key in ('grass_tint','foliage_tint','water_tint'):data[key]=c[key].astype('u4')
    args.output.parent.mkdir(parents=True,exist_ok=True)
    with NamedTemporaryFile(dir=args.output.parent,delete=False) as temp:
        np.savez_compressed(temp,**data)
    os.replace(temp.name,args.output)
    print(args.output,data['valid'].sum(),'samples;',len(np.unique(climate_b)),'biomes;',
          int(np.count_nonzero(coverage)),'with estimated canopy;',int(sea_mask.sum()),'estimated water surfaces')
if __name__=='__main__':
    main()
