"""Structure resource preparation. No seed, saved chunks or cameras are inputs."""
import argparse
import json
from pathlib import Path
import zipfile

from region_structures import template


def state_text(state):
    if isinstance(state,str):
        return state
    name = state['id']
    props = state.get('properties',{})
    if not props:
        return name
    return name+'['+','.join(k+'='+v for k,v in sorted(props.items()))+']'


def pools(source):
    prefix = ('data/minecraft/worldgen/template_pool/village/','data/minecraft/worldgen/template_pool/trail_ruins/','data/minecraft/worldgen/template_pool/trial_chambers/')
    for name in sorted(source.namelist()):
        if name.startswith(prefix) and name.endswith('.json'):
            for part in json.loads(source.read(name))['elements']:
                yield part['element']


def processors(source, element):
    name = element.get('processors')
    if not isinstance(name,str):
        if name and name.get('processors'):
            raise ValueError('Unsupported inline template processors')
        return [],0
    pipeline = json.loads(source.read('data/minecraft/worldgen/processor_list/'+name.removeprefix('minecraft:')+'.json'))['processors']
    rules,limit = [],0
    for stage in pipeline:
        if stage['processor_type']=='minecraft:rule' and not rules and not limit:
            rules=stage['rules']
            continue
        if name=='minecraft:trial_chambers_copper_bulb_degradation' and stage=={'processor_type':'minecraft:protected_blocks','value':'#minecraft:features_cannot_replace'}:
            # Evaluated on the actual target after resolving the position roll.
            continue
        if stage['processor_type']!='minecraft:capped' or stage['delegate']['processor_type']!='minecraft:rule':
            raise ValueError('Unsupported template processor for '+name)
        # Both archaeology passes re-create the same shuffle. A cell
        # changed by the first is ineligible in the second; their loot
        # tables differ, but their visible state is identical.
        rule,=stage['delegate']['rules']
        pred=rule['input_predicate']
        if pred!={'predicate_type':'minecraft:tag_match','tag':'minecraft:trail_ruins_replaceable'} or rule['output_state']!='minecraft:suspicious_gravel' or rule['location_predicate']['predicate_type']!='minecraft:always_true':
            raise ValueError('Unsupported capped placement for '+name)
        if json.loads(source.read('data/minecraft/tags/block/trail_ruins_replaceable.json'))['values']!=['minecraft:gravel']:
            raise ValueError('Unexpected archaeology predicate')
        limit+=stage['limit']
    return rules,limit


def prepare(directory, jar):
    """Collect the states that must be baked and rotated by the stock model manager."""
    states = set()
    with zipfile.ZipFile(jar) as source:
        prefix = 'data/minecraft/structure/'
        for name in sorted(source.namelist()):
            if not name.startswith(tuple(prefix+k+'/' for k in ('village','abandoned_camp','shipwreck','trail_ruins','igloo','pillager_outpost','desert_well','trial_chambers'))) or not name.endswith('.nbt'):
                continue
            data = template(source,name[len(prefix):-4])
            for palette in data['palettes'] if 'palettes' in data else [data['palette']]:
                for state in palette:
                    if state['id'] not in ('minecraft:jigsaw','minecraft:structure_block'):
                        name_text = state_text(state)
                        states.add(name_text)
                        if name.startswith(prefix+'shipwreck/') and 'waterlogged=false' in name_text:
                            states.add(name_text.replace('waterlogged=false','waterlogged=true'))
            for block in data['blocks']:
                final = block.get('nbt',{}).get('final_state')
                if final:
                    states.add(final)
        for element in pools(source):
            pipeline,limit=processors(source,element)
            if limit:
                states.add('minecraft:suspicious_gravel')
            for rule in pipeline:
                states.add(state_text(rule['output_state']))
    # Neighbor updates can change the shape after the template is placed.
    for key in ('stone_brick_stairs','mossy_stone_brick_stairs','blackstone_stairs','polished_blackstone_brick_stairs'):
        for half in ('top','bottom'):
            states.add('minecraft:'+key+'[facing=north,half='+half+',shape=straight,waterlogged=false]')
    for value in sorted(states):
        block,_,text=value.partition('[')
        if not block.endswith('_stairs'):
            continue
        # Template palettes may include only an east-facing stair, and
        # jigsaw final states can omit properties. Bake one north-facing
        # instance of every join, then rotate it with the model manager.
        props=dict(pair.split('=',1) for pair in text.rstrip(']').split(',') if pair)
        half=props.get('half','bottom')
        wet=props.get('waterlogged','false')
        for shape in ('straight','inner_left','inner_right','outer_left','outer_right'):
            states.add(f'{block}[facing=north,half={half},shape={shape},waterlogged={wet}]')
    states.add('minecraft:jack_o_lantern')
    states.discard('minecraft:structure_void')
    directory.mkdir(parents=True,exist_ok=True)
    (directory/'template-states.txt').write_text(''.join(s+'\n' for s in sorted(states)))


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('assets',type=Path)
    parser.add_argument('jar',type=Path)
    args=parser.parse_args()
    prepare(args.assets,args.jar)


def template_ids(directory):
    import numpy as np
    names=(directory/'region-states.txt').read_text().splitlines()
    physical=names.index('minecraft:glow_lichen')+1
    tags=np.fromfile(directory/'region-placement.be','>u2')
    rotations=np.fromfile(directory/'template-rotations.be','>u4').reshape(-1,4)
    text=(directory/'template-states.txt').read_text().splitlines()
    if len(text)!=len(rotations) or np.any(rotations>=len(names)):
        raise ValueError('Missing rotated block models')
    # Keep only the predicates needed by decoration in the byte column.
    # Rendering and face support use the original 16-bit model identity.
    # A stamped template already has an exact model per position. Reuse
    # structure-only representatives for the partial and full solid groups.
    # Region.model resolves both through the stamp before face/lighting tests.
    representatives=[names.index('minecraft:'+name) for name in ('stone_brick_stairs','chiseled_stone_bricks','yellow_terracotta','cobweb','muddy_mangrove_roots')]
    growth=np.fromfile(directory/'region-growth.bin','u1')
    def predicates(index):
        return int(tags[index])&~63,int(growth[index])
    kinds={predicates(i):i for i in representatives}
    properties=sorted({predicates(i) for i in np.unique(rotations) if i>=physical}-kinds.keys())
    kinds.update({t:physical+i for i,t in enumerate(properties)})
    if physical+len(properties)>256:
        raise ValueError('Too many different structure placement predicates')
    np.array([*tags[:physical],*(t for t,g in properties)],'<u2').tofile(directory/'placement.bin')
    np.array([*growth[:physical],*(g for t,g in properties)],'u1').tofile(directory/'growth.bin')
    (directory/'placement-classes.txt').write_text(''.join(f'{i+physical} {t:04x} {g:02x}\n' for i,(t,g) in enumerate(properties)))
    ids={}
    for state,turns in zip(text,rotations.tolist()):
        row=[]
        for index in turns:
            if names[index] in ('minecraft:air','minecraft:cave_air'):
                row.append(0)
                continue
            kind=index if index<physical else kinds[predicates(index)]
            row.append(index+(kind<<14))
        ids[state]=row

    return names,ids


def compile_stairs(directory,ids):
    """Map each rotated stair to its orientation and the five possible joins."""
    import numpy as np
    import re
    names=(directory/'region-states.txt').read_text().splitlines()
    rows=np.zeros((len(names),6),'<u2')
    for state in ids:
        match=re.fullmatch(r'(minecraft:\w+_stairs)\[facing=north,half=(top|bottom),shape=straight,waterlogged=(true|false)\]',state)
        if not match:
            continue
        for turn in range(4):
            facing=1+turn+4*int(match[2]=='bottom')
            shapes=('straight','inner_left','inner_right','outer_left','outer_right')
            models=[ids[state.replace('shape=straight','shape='+shape)][turn]&16383 for shape in shapes]
            rows[models]=[facing,*models]
    rows.tofile(directory/'stairs.bin')


def compile_blocks(directory,source,templates,prefix,buried,keep_air=False):
    """Compile per-column placement rules with material identities for all rotations."""
    import numpy as np
    from collections import defaultdict
    from functools import lru_cache

    names,ids=template_ids(directory)
    @lru_cache(None)
    def members(tag):
        result=set()
        resource='data/minecraft/tags/block/'+tag.removeprefix('minecraft:')+'.json'
        for value in json.loads(source.read(resource))['values']:
            if value.startswith('#'):
                result.update(members(value[1:]))
            else:
                result.add(value)
        return result

    # The input state is fixed. Keep only matching tests, but preserve all
    # matching random draws in their original order and seed them on device.
    filters={}
    def select(state,processors):
        name=state.split('[')[0]
        applicable=[]
        for r in processors:
            src=r['input_predicate']
            key=src['predicate_type'].split(':')[-1]
            if key in ('block_match','random_block_match'):
                if name!=src['block']:
                    continue
            elif key=='blockstate_match':
                if state!=state_text(src['block_state']):
                    continue
            elif key=='tag_match':
                if name not in members(src['tag']):
                    continue
            else:
                raise ValueError('Unsupported source predicate '+key)
            dest=r['location_predicate']
            where=-1
            if dest['predicate_type']=='minecraft:block_match':
                where=names.index(dest['block'])
            elif dest['predicate_type']!='minecraft:always_true':
                raise ValueError('Unsupported template location predicate')
            if 'position_predicate' in r:
                raise ValueError('Unexpected position predicate')
            chance=int(np.float32(src.get('probability',-1)).view('u4'))
            applicable.append((where,chance,state_text(r['output_state'])))
        return tuple(applicable)

    stream=[[0,0,0,0]]
    def encode(state,tests):
        key=state,tests
        if key not in filters:
            filters[key]=len(stream)
            stream.append([len(tests),0,0,0])
            stream.append(ids[state])
            for where,chance,result in tests:
                stream.append([where,chance,0,0])
                stream.append(ids[result])
        return filters[key]

    # StructureTemplate sorts full shapes before partial shapes, then NBT
    # cells. The capped processors shuffle *that* list before chunk clipping.
    full=np.fromfile(directory/'region-template-full.bin','u1')
    def placement_order(block):
        state=state_text(data['palette'][block['state']])
        group=2 if 'nbt' in block else 1-int(full[ids[state][0]&16383])
        x,y,z=block['pos']
        return group,y,x,z

    row_offsets={}
    for (location,rigid,processor),row in templates.items():
        data=template(source,location)
        overlay = {}
        if isinstance(processor,tuple):
            location2,integrity=processor
            extra=template(source,location2)
            # BlockRotProcessor keeps u <= integrity. Convert to the
            # strict comparison used by the position-seeded rule stream.
            threshold=int(np.nextafter(np.float32(integrity),np.float32(2)).view('u4'))
            for b in extra['blocks']:
                state=state_text(extra['palette'][b['state']])
                if state.startswith('minecraft:jigsaw'):
                    state=b['nbt']['final_state']
                if state not in ('minecraft:air','minecraft:structure_void'):
                    overlay[tuple(b['pos'])]=((-1,threshold,state),)
            processor=None
        pipeline,limit=processors(source,dict(processors=processor))
        by_column=defaultdict(list)
        width,_,length=data['size']
        cells=data['blocks']
        if limit and (not buried or not rigid or limit>9 or len(cells)>1024):
            raise ValueError('Unsupported archaeology piece or replacement limit')
        shuffled=[]
        for block in sorted(cells,key=placement_order) if limit else cells:
            state=state_text(data['palette'][block['state']])
            if state.startswith('minecraft:jigsaw'):
                state=block['nbt']['final_state']
            if state in ('minecraft:structure_void','minecraft:structure_block') or state.startswith('minecraft:structure_block['):
                continue
            tests=overlay.pop(tuple(block['pos']),None) or select(state,pipeline)
            if state=='minecraft:air' and not tests and not (buried or keep_air):
                continue
            x,y,z=block['pos']
            rules=encode(state,tests)
            by_column[z*width+x].append([y,rules,len(shuffled),0])
            if limit:
                if any(dest!=-1 or result=='minecraft:gravel' for dest,_,result in tests):
                    raise ValueError('Archaeology must resolve independently of the target cell')
                shuffled.append([x,y,z,rules if state=='minecraft:gravel' else 0])
        for (x,y,z),tests in overlay.items():
            by_column[z*width+x].append([y,encode('minecraft:air',tests),0,0])
        if buried:
            if not limit:
                raise ValueError('Expected an archaeology processor on every buried piece')
            stream.extend(shuffled)
            stream.append([len(shuffled),limit,ids['minecraft:gravel'][0],ids['minecraft:suspicious_gravel'][0]])
        first=row_offsets[row]=len(stream)
        stream.extend([None]*(width*length))
        for i in range(width*length):
            cells=by_column[i]
            stream[first+i]=[len(stream),len(cells),0,0]
            stream.extend(cells)
    np.asarray(stream,'<i8').astype('<i4').tofile(directory/(prefix+'-blocks.bin'))
    return row_offsets


def compile_igloo(directory, source, ids, placement, mask):
    """All three pieces rotate about the same world X, Z pivot, including the entrance probe."""
    import numpy as np

    if placement['type']!='minecraft:random_spread' or placement.get('spread_type','linear')!='linear':
        raise ValueError('Unsupported igloo spacing')
    rows=[(placement['spacing'],placement['separation'],placement['salt'],ids['minecraft:snow_block'][0]),mask,None,None,None]
    for i,(name,dx,dz) in enumerate([('top',0,0),('middle',2,4),('bottom',0,-2)]):
        data=template(source,'igloo/'+name)
        first=len(rows)
        for cell in data['blocks']:
            x,y,z=cell['pos']
            state=data['palette'][cell['state']]
            if state['id']=='minecraft:structure_block':
                continue
            rows.append((x+dx,y,z+dz,int(name=='top' and (x,y,z)==(3,0,5))))
            rows.append(ids[state_text(state)])
        rows[2+i]=(first,len(rows),0,0)
    np.array(rows,'<i4').tofile(directory/'igloos.bin')


def compile_jungle_temple(directory, ids, placement, mask, step):
    """Preserve the selector draw number even when an earlier placement was overwritten."""
    import numpy as np

    if placement['type']!='minecraft:random_spread' or placement.get('spread_type','linear')!='linear':
        raise ValueError('Unsupported jungle temple spacing')
    templates=[[] for _ in range(4)]
    for line in (directory/'temple.txt').read_text().splitlines():
        orientation,x,y,z,draw,name=line.split()
        x,y,z,draw=map(int,(x,y,z,draw))
        if not (0<=x<16 and 0<=z<16 and -4<=y<=9) or (draw and name!='minecraft:cobblestone'):
            raise ValueError('Unexpected jungle temple cell')
        templates[int(orientation)].append((draw,z*16+x,y+388,ids[name][0]))
    rows=[(placement['spacing'],placement['separation'],placement['salt'],step),mask,(ids['minecraft:mossy_cobblestone'][0],0,0,0)]
    rows.extend([None]*4)
    for turn,template in enumerate(templates):
        width=1+max(cell[1]%16 for cell in template)
        depth=1+max(cell[1]//16 for cell in template)
        if sorted((width,depth))!=[12,15]:
            raise ValueError('Unexpected jungle temple footprint')
        rows[3+turn]=(len(rows),len(template),width,depth)
        rows.extend(sorted(template))
    np.array(rows,'<u4').tofile(directory/'temple.bin')


def compile_shipwrecks(directory, source, placement, masks, beach_index):
    """Preserve the weighted draw order of ocean and beach wrecks, including all palettes."""
    from collections import defaultdict
    import numpy as np

    if placement.get('spread_type','linear')!='linear' or placement['separation']<3:
        raise ValueError('Overlapping or nonlinear shipwreck candidates')
    _,ids=template_ids(directory)
    families=['with_mast']+[side+'_'+part for side in ['upsidedown','sideways','rightsideup'] for part in ['full','fronthalf','backhalf']]
    ocean=families+[name+'_degraded' for name in families]
    beach=[name for name in ocean if not name.startswith('upsidedown') and not (name.startswith('sideways') and name.endswith('_degraded'))]
    rows=[(placement['spacing'],placement['separation'],placement['salt'],beach_index),*masks,(len(ocean),len(beach),0,0)]
    rows.extend([None]*(len(ocean)+len(beach)))
    offsets={}
    for name in ocean:
        data=template(source,'shipwreck/'+name)
        width,height,length=data['size']
        if width>16 or height>32 or length>32:
            raise ValueError('Unsupported wreck footprint')
        palettes=data['palettes']
        first=offsets[name]=len(rows)
        rows.append((width,height,length,len(palettes)))
        rows.extend([None]*(width*length))
        columns=defaultdict(list)
        states={}
        for block in data['blocks']:
            x,y,z=block['pos']
            index=block['state']
            if palettes[0][index]['id'] in ('minecraft:structure_block','minecraft:structure_void','minecraft:air'):
                continue
            if index not in states:
                states[index]=len(rows)
                for palette in palettes:
                    key=state_text(palette[index])
                    rows.append(ids[key])
                    rows.append(ids[key.replace('waterlogged=false','waterlogged=true')])
            columns[z*width+x].append((y,states[index],0,0))
        for i in range(width*length):
            cells=columns[i]
            rows[first+1+i]=(len(rows),len(cells),0,0)
            rows.extend(cells)
    for n,name in enumerate(ocean+beach):
        rows[4+n]=(offsets[name],0,0,0)
    np.asarray(rows,'<i8').astype('<i4').tofile(directory/'shipwrecks.bin')
