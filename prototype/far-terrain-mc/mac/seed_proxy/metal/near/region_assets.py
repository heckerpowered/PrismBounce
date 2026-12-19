"""Pack resource-only 26.3 templates, biome tints and decoration membership."""
import argparse, json, struct, zipfile
from pathlib import Path
from io import BytesIO
import numpy as np
from PIL import Image
from region_materials import compile_surface
from region_trials import compile_trials
from region_structures import compile_city, compile_structures, compile_jigsaws

def classify_faces(models, info):
    """Classify the unshifted local quad once, before random plant offsets."""
    vertices=models[:,5:].reshape(-1,4,5)[:,:,:3].view('<f4')
    low,high=vertices.min(axis=1),vertices.max(axis=1)
    face=models[:,2]
    axis=np.array([1,1,2,2,0,0])[face]
    row=np.arange(len(models))
    planar=low[row,axis]==high[row,axis]
    outside=np.where(face&1,high[row,axis]>.9999,low[row,axis]<.0001)
    state=(models[:,0]&65535)//4
    full=(info[state,3]&(1<<30))!=0
    cubic=planar & (outside|full)
    partial=(low>=.0001)|(high<=.9999)
    partial[row,axis]=False
    models[:,0] |= (~cubic).astype('<u4')<<19
    models[:,0] |= partial.any(axis=1).astype('<u4')<<20


def feature_indices(path):
    steps={}
    for line in (path/'indices.txt').read_text().splitlines():
        step,i,name=line.split()
        row=steps.setdefault(int(step),{})
        if int(i)!=len(row) or name in row:
            raise ValueError('Incomplete or duplicated decoration sequence at '+line)
        row[name]=int(i)
    # All of these indices enter the seed stream or a GPU bit mask.
    required={
        1:{0:'lake_lava_underground',1:'lake_lava_surface'},
        2:{0:'iceberg_packed',1:'iceberg_blue',2:'amethyst_geode',3:'large_dripstone',4:'forest_rock'},
        3:{2:'monster_room',3:'monster_room_deep'},
        4:{0:'ice_spike',1:'ice_patch',2:'desert_well',3:'blue_ice'},
        6:{**{i:'ore_'+key for i,key in enumerate((
            'dirt','gravel','granite_upper','granite_lower','diorite_upper','diorite_lower','andesite_upper','andesite_lower',
            'tuff','coal_upper','coal_lower','iron_upper','iron_middle','iron_small','gold','gold_lower','redstone','redstone_lower',
            'diamond','diamond_medium','diamond_large','diamond_buried','lapis','lapis_buried','copper_large','copper'))},
            26:'underwater_magma',27:'ore_clay',28:'ore_gold_extra',29:'disk_grass',30:'disk_sand',31:'disk_clay',32:'disk_gravel',33:'ore_emerald'},
        7:{2:'sulfur_spike_cluster',3:'sulfur_spike',4:'dripstone_cluster',5:'pointed_dripstone'},
        8:{0:'spring_water',1:'spring_lava',2:'spring_lava_frozen'},
        9:{0:'glow_lichen',5:'trees_dappled_forest',6:'brown_mushroom_dappled_forest',7:'patch_red_shrub',8:'trees_badlands',16:'pale_garden_vegetation',17:'pale_moss_patch',18:'pale_garden_flowers',19:'flower_pale_garden',28:'trees_birch_and_oak_leaf_litter',30:'lush_caves_ceiling_vegetation',31:'cave_vines',32:'lush_caves_clay',33:'lush_caves_vegetation',34:'rooted_azalea_tree',35:'spore_blossom',36:'classic_vines_cave_feature',42:'trees_windswept_forest',44:'trees_old_growth_pine_taiga',45:'trees_old_growth_spruce_taiga',47:'trees_grove',48:'trees_windswept_hills',49:'trees_snowy',50:'trees_mangrove',51:'trees_swamp',52:'flower_swamp',59:'trees_cherry',68:'patch_waterlily',86:'patch_cactus_desert',87:'patch_cactus_decorated',99:'warm_ocean_vegetation',101:'sea_pickle',108:'kelp_cold'},
        10:{0:'freeze_top_layer'},
    }
    for step,expected in required.items():
        for index,name in expected.items():
            if steps.get(step,{}).get('minecraft:'+name)!=index:
                raise ValueError(f'Expected {name} at step {step}, index {index}')
    if len(steps[9])>128:
        raise ValueError('Decoration indices exceed GPU mask width')
    # Disk features have their own biome mask. Save bit 29 for emerald,
    # preserving its original feature index (33) in the seed stream.
    return steps[9],{name:(29 if i==33 else i) for name,i in steps[6].items() if i<=28 or i==33}


def check_ore_neighbors(path, names, info, flags):
    """Only the emitting face needs its ore grade when neighbors agree on all visibility, support and lighting inputs."""
    count=len(names)
    sides=np.fromfile(path/'region-sides.bin','u1').reshape(count,count,6)
    shapes=np.fromfile(path/'light-shapes.bin','u1')[-count:]
    emission=np.fromfile(path/'region-emission.bin','u1')
    for name in ('coal','gold','redstone','diamond','lapis','emerald','iron','copper'):
        a=names.index('minecraft:'+name+'_ore')
        b=names.index('minecraft:deepslate_'+name+'_ore')
        same_state=np.array_equal(info[a],info[b]) and flags[a]==flags[b] and shapes[a]==shapes[b] and emission[a]==emission[b]
        if not same_state or not np.array_equal(sides[:,a],sides[:,b]) or not np.array_equal(sides[a],sides[b]):
            raise ValueError(f'Neighbor queries must preserve both grades of {name} ore with these resources')


def prepare(path, jar, terrain):
    models = np.fromfile(path/'region-models.be', '>u4').astype('<u4').reshape(-1, 25)
    info = np.fromfile(path/'state-info.be', '>u4').astype('<u4').reshape(-1, 4)
    keys=models[:,0]&65535
    names = (path/'region-states.txt').read_text().splitlines()
    lichen=names.index('minecraft:glow_lichen')
    if names[97:99]!=['minecraft:pale_hanging_moss']*2 or names[lichen-27:lichen-23]!=['minecraft:shelf_mushroom','minecraft:red_shrub','minecraft:short_dry_grass','minecraft:tall_dry_grass']:
        raise ValueError('Regenerate RegionModels with the expanded growth palette')
    shafts=['minecraft:dark_oak_planks','minecraft:cobweb','minecraft:iron_chain','minecraft:spawner']+['minecraft:rail']*2+['minecraft:wall_torch']+['minecraft:pointed_dripstone']*2+['minecraft:oak_fence']*4+['minecraft:dark_oak_fence']*4
    additions=['minecraft:'+key for key in ('smooth_basalt','amethyst_block','budding_amethyst','small_amethyst_bud','cactus','cactus_flower')]
    if names[lichen-len(shafts)-len(additions):lichen]!=shafts+additions:
        raise ValueError('Regenerate RegionModels with mineshaft, geode and cactus states')
    models_by_mask=['minecraft:glow_lichen']*63+['minecraft:cocoa']*12+['minecraft:red_mushroom_block']*32+['minecraft:brown_mushroom_block']*16+['minecraft:wildflowers']*16+['minecraft:pink_petals']*16+['minecraft:shelf_mushroom']*8+['minecraft:pale_moss_carpet']*96
    models_by_mask+=['minecraft:'+key for key in ('small_amethyst_bud','medium_amethyst_bud','large_amethyst_bud','amethyst_cluster') for _ in range(12)]
    plants=['leaf_litter','tube_coral_block','tube_coral','tube_coral_wall_fan','sea_pickle','spore_blossom','cave_vines','cave_vines_plant','azalea','flowering_azalea','small_dripleaf','small_dripleaf','big_dripleaf','big_dripleaf','big_dripleaf_stem','big_dripleaf_stem']
    if names[41:57]!=['minecraft:'+k for k in plants]:
        raise ValueError('Regenerate RegionModels with sparse litter, reef and cave plants')
    corals=['tube','brain','bubble','fire','horn']
    models_by_mask+=['minecraft:leaf_litter']*16
    models_by_mask+=['minecraft:'+k+'_coral'+suffix for suffix in ('_block','','_fan','_wall_fan') for k in corals for _ in range(4 if suffix=='_wall_fan' else 1)]
    models_by_mask+=['minecraft:sea_pickle']*4+['minecraft:cave_vines']*2+['minecraft:cave_vines_plant']*2
    models_by_mask+=['minecraft:small_dripleaf']*16+['minecraft:big_dripleaf']*8+['minecraft:big_dripleaf_stem']*8
    models_by_mask+=['minecraft:deepslate_'+k+'_ore' for k in ('coal','gold','redstone','diamond','lapis','emerald')]
    models_by_mask+=['minecraft:wall_torch']*4+['minecraft:pointed_dripstone']*20+['minecraft:sulfur_spike']*20
    if names[135]!='minecraft:diamond_ore':
        raise ValueError('Regenerate the ore palette')
    if len(info)!=len(names) or names[lichen:lichen+len(models_by_mask)]!=models_by_mask or lichen>=256 or len(info)>16384:
        raise ValueError('Regenerate the compact physical palette and multipart lichen models')
    if (path/'region-emission.bin').stat().st_size != len(info) or np.any(np.diff(keys.astype(int)) < 0) or (path/'region-sides.bin').stat().st_size != 6 * len(info)**2:
        raise ValueError('Expected RegionModels state order and side table')
    for table,size in [('light-shapes.bin',256+256*256+len(info)),('support-top.bin',len(info)),('support-snow.bin',len(info)),('feature-support.bin',len(info)),('structure-support.bin',len(info)),('region-growth.bin',len(info))]:
        if (path/table).stat().st_size!=size:
            raise ValueError('Regenerate the model export for '+table)
    features,minerals=feature_indices(path)
    flags = np.fromfile(path/'region-placement.be', '>u2')
    if len(flags)!=len(info) or not (flags[names.index('minecraft:oak_leaves')] & 0x4000 and flags[names.index('minecraft:grass_block')] & 0x80):
        raise ValueError('Expected a model export with the loaded block tags')
    check_ore_neighbors(path,names,info,flags)
    flags.astype('<u2').tofile(path/'model-flags.bin')
    classify_faces(models,info)
    models.tofile(path/'models.bin')
    np.searchsorted(keys, np.arange(4*len(info)+1)).astype('<u4').tofile(path/'ranges.bin')
    info.tofile(path/'states.bin')
    sprites = np.fromfile(path/'fluid-sprites.be', '>f4').astype('<f4')
    if sprites.size != 12 or not np.isfinite(sprites).all():
        raise ValueError('Expected still, flowing and overlay regions of the block atlas')
    sprites.tofile(path/'fluid-sprites.bin')
    # Mth.sin and Mth.cos share a table evaluated at double precision,
    # then stored as float. Drift by even one ULP can move a tunnel wall.
    import math
    np.array([math.sin(i/10430.378350470453) for i in range(65536)],dtype='<f4').tofile(path/'carve-sines.bin')
    mineral_masks=[]
    biomes = json.loads(terrain.read_text())['biome_names']
    with zipfile.ZipFile(jar) as source, (path/'biomes.bin').open('wb') as out:
        compile_surface(path,source,terrain,biomes)
        compile_city(path,source,biomes)
        compile_trials(path,source,biomes)
        compile_jigsaws(path,source,biomes,'trail_ruins','trail')
        compile_jigsaws(path,source,biomes,'pillager_outposts','outpost')
        compile_jigsaws(path,source,biomes,'villages','village')
        compile_jigsaws(path,source,biomes,'abandoned_camp','camp')
        compile_structures(path,source,biomes)
        # The climate table includes every dimension. Only overworld features
        # participate in the generator's topological order.
        overworld = set(json.loads(source.read('data/minecraft/tags/worldgen/biome/is_overworld.json'))['values'])
        maps = {k:Image.open(BytesIO(source.read('assets/minecraft/textures/colormap/'+k+'.png'))).convert('RGB') for k in ('grass','foliage','dry_foliage')}
        for name in biomes:
            biome=json.loads(source.read('data/minecraft/worldgen/biome/'+name.split(':')[1]+'.json'))
            if name in overworld and not {'minecraft:monster_room','minecraft:monster_room_deep'}.issubset(biome['features'][3]):
                raise ValueError('Unexpected biome restriction on monster rooms')
            ores=biome['features'][6] if len(biome['features'])>6 else []
            mineral_masks.append(sum(1<<minerals[f] for f in set(ores) if f in minerals))
            effect=biome.get('effects',{})
            temp,rain=[float(np.float32(biome[k])) for k in ('temperature','downfall')]
            x,y=np.clip([temp,rain],0.,1.)
            colors=[]
            for k,palette in maps.items():
                rgb=palette.getpixel((int((1-x)*255),int((1-y*x)*255)))
                color=int(effect.get(k+'_color','#'+bytes(rgb).hex())[1:],16)
                if k=='grass' and effect.get('grass_color_modifier')=='dark_forest':
                    color=((color&0xfefefe)+0x28340a)>>1
                colors.append(color)
            bits=[0]*4
            for f in (biome['features'][9] if len(biome['features'])>9 else []):
                if f not in features and name not in overworld:
                    continue
                i=features[f]
                bits[i//32]|=1<<(i%32)
            water=int(effect.get('water_color','#3f76e4')[1:],16)
            disks=sum(1<<i for i,kind in enumerate(('grass','sand','clay','gravel')) if 'minecraft:disk_'+kind in ores)
            lakes=biome['features'][1] if len(biome['features'])>1 else []
            environment=disks
            if 'minecraft:lake_lava_underground' in lakes: environment|=16
            if 'minecraft:lake_lava_surface' in lakes: environment|=32
            if effect.get('grass_color_modifier')=='swamp': environment|=64
            springs=biome['features'][8] if len(biome['features'])>8 else []
            for i,kind in enumerate(('spring_water','spring_lava','spring_lava_frozen')):
                if 'minecraft:'+kind in springs: environment|=128<<i
            spikes=biome['features'][7] if len(biome['features'])>7 else []
            for i,kind in enumerate(('sulfur_spike_cluster','sulfur_spike','dripstone_cluster','pointed_dripstone')):
                if 'minecraft:'+kind in spikes: environment|=1<<(10+i)
            if len(biome['features'])>2 and 'minecraft:large_dripstone' in biome['features'][2]: environment|=1<<14
            out.write(struct.pack('<3If6I',*colors,temp,*bits,water,environment))
    np.array(mineral_masks,'<u4').tofile(path/'minerals.bin')
    indices=[names.index('minecraft:'+name) for name in ('wildflowers','pink_petals','poplar_log','glow_lichen')]
    np.array([*indices,lichen+len(models_by_mask),len(names)],'<u4').tofile(path/'palette.bin')

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    for arg in ('assets','jar','terrain'):
        parser.add_argument(arg,type=Path)
    args=parser.parse_args()
    prepare(args.assets,args.jar,args.terrain)
