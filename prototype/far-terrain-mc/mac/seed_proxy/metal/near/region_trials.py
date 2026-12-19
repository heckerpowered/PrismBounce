"""Compile the rigid trial chamber graph. Never read generated starts or blocks."""
import json

import numpy as np

from region_structures import template


def trial_aliases(structure):
    # All entries in a random_group share one draw. The positional RNG
    # that makes these decisions is independent of the layout stream.
    for item in structure['pool_aliases']:
        if item['type']=='minecraft:random':
            yield [{item['alias']:v['data']} for v in item['targets'] for _ in range(v['weight'])]
        elif item['type']=='minecraft:random_group':
            yield [{b['alias']:b['target'] for b in v['data']} for v in item['groups'] for _ in range(v['weight'])]
        else:
            raise ValueError('Unsupported trial chamber alias')


def compile_trials(output,source,biomes):
    def resource(name):
        return json.loads(source.read('data/minecraft/'+name+'.json'))

    def pool(key):
        return resource('worldgen/template_pool/'+key.removeprefix('minecraft:'))

    placement=resource('worldgen/structure_set/trial_chambers')['placement']
    config=resource('worldgen/structure/trial_chambers')
    height=config['start_height']
    if (placement['spacing'],placement['separation'])!=(34,12) or height['type']!='minecraft:uniform' or config['use_expansion_hack'] or config['terrain_adaptation']!='encapsulate' or 'start_jigsaw_name' in config or 'project_start_to_heightmap' in config:
        raise ValueError('Unsupported trial chamber placement')
    if config['max_distance_from_center']>116 or config['biomes']!='#minecraft:has_structure/trial_chambers':
        raise ValueError('Unsupported trial chamber footprint or biome filter')
    allowed=set(resource('tags/worldgen/biome/has_structure/trial_chambers')['values'])
    minimum=height['min_inclusive']['absolute']
    maximum=height['max_inclusive']['absolute']
    table=[[minimum,maximum-minimum+1,config['size'],config['max_distance_from_center']],[placement['salt'],config['start_pool'],config['dimension_padding'],0]]
    table.extend([int(name in allowed),0,0,0] for name in biomes)
    names={}
    directions=['east','south','west','north','up','down']

    def symbol(name):
        return names.setdefault(name,len(names)+1)

    def shape(key):
        t=template(source,key)
        links=[b for b in t['blocks'] if b.get('nbt',{}).get('id')=='minecraft:jigsaw']
        if len(links)>48:
            raise ValueError('Too many chamber connectors in '+key)
        rows=[[*t['size'],len(links)]]
        for block in sorted(links,key=lambda b:tuple(b['pos'][k] for k in (1,0,2))):
            meta=block['nbt']
            front,top=t['palette'][block['state']]['properties']['orientation'].split('_')
            selection=meta.get('selection_priority',0)
            placement=meta.get('placement_priority',0)
            if not 0<=placement<4 or not 0<=selection<=255 or meta['joint'] not in ('aligned','rollable'):
                raise ValueError('Unsupported trial chamber connector in '+key)
            flags=directions.index(front)+8*directions.index(top)+64*int(meta['joint']=='rollable')
            rows.append([*block['pos'],flags])
            rows.append([symbol(meta['name']),symbol(meta['target']),meta['pool'],selection*4+placement])
        return rows

    pending=[config['start_pool']]
    pools={'minecraft:empty':0}
    groups=list(trial_aliases(config))
    if len(groups)!=3:
        raise ValueError('Unsupported trial spawner alias group count')
    table[1][3]=len(table)
    table.append([*(len(group) for group in groups),0])
    for index,choices in enumerate(groups):
        for name in choices[0]:
            pools[name]=-len(table)
            table.append([index,0,0,0])
            for choice in choices:
                pending.append(choice[name])
                table.append([0,choice[name],0,0])
    pieces={}
    for key in pending:
        if key in pools:
            continue
        p=pool(key)
        fallback=p['fallback']
        pending.append(fallback)
        draws=[]
        for entry in p['elements']:
            element=entry['element']
            kind=element['element_type']
            if kind=='minecraft:empty_pool_element':
                offset=0
            elif kind=='minecraft:single_pool_element' and element['projection']=='rigid':
                location=element['location']
                processors=element['processors']
                if processors=={'processors':[]}:
                    processors=None
                if processors not in (None,'minecraft:trial_chambers_copper_bulb_degradation'):
                    raise ValueError('Unsupported trial processor for '+location)
                identity=(location,True,processors)
                if identity not in pieces:
                    pieces[identity]=len(table)
                    rows=shape(location)
                    pending.extend(row[2] for row in rows[2::2])
                    rows.insert(1,[1,int(processors is not None),0,0])
                    table.extend(rows)
                offset=pieces[identity]
            else:
                raise ValueError('Unsupported element in '+key)
            draws.extend([offset]*entry['weight'])
        pools[key]=len(table)
        table.append([len(draws),fallback,0,0])
        # A failed template stays impossible until the next link. Multiple
        # entries may have the same resource because of the pool weights.
        distinct=list(dict.fromkeys(draws))
        if len(distinct)>32:
            raise ValueError('Too many distinct templates in '+key)
        table.extend([i,distinct.index(i),0,0] for i in draws)
    for row in table:
        for field in (1,2):
            if isinstance(row[field],str):
                row[field]=pools[row[field]]
    for offset in (v for v in pools.values() if v>0):
        count,fallback,_,_=table[offset]
        if count+(table[fallback][0] if fallback else 0)>1248:
            raise ValueError('Too many weighted trial chamber choices')
    from region_templates import compile_blocks
    columns=compile_blocks(output,source,pieces,'trial',False,keep_air=True)
    for row,start in columns.items():
        table[row+1][2]=start
    np.asarray(table,dtype='<i4').tofile(output/'trial-pools.bin')
