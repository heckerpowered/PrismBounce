"""Specialize the 26.3 surface-rule tree for each biome, without world data."""
import json
import struct
from functools import cache


def float_bits(x):
    return struct.unpack('<i',struct.pack('<f',max(-1e30,min(x,1e30))))[0]


def compile_surface(path, source, terrain, biomes):
    # The router and this compiler must agree about noise stack indices.
    stacks = list(json.loads(terrain.with_name('overworld_ir.json').read_text())['noises'])
    expected = ('badlands_pillar','badlands_pillar_roof','badlands_surface','clay_bands_offset','iceberg_pillar','iceberg_pillar_roof','iceberg_surface','surface','surface_secondary')
    if [biomes[i] for i in (12,15,20,23,27,38,39)] != ['minecraft:deep_frozen_ocean','minecraft:desert','minecraft:eroded_badlands','minecraft:frozen_ocean','minecraft:ice_spikes','minecraft:old_growth_pine_taiga','minecraft:old_growth_spruce_taiga']:
        raise ValueError('Incompatible pillar biomes')
    if [stacks[i] for i in (4,5,6,11,16,17,18,47,48)] != ['minecraft:'+key for key in expected]:
        raise ValueError('Incompatible overworld noise stack order')
    states = (path/'region-states.txt').read_text().splitlines()

    @cache
    def read(kind, name):
        key = name.removeprefix('minecraft:')
        return json.loads(source.read(f'data/minecraft/worldgen/material_{kind}/{key}.json'))

    # The underground branch runs even below the preliminary surface.
    # Its three intervals use an independent 3D noise, never the XZ sample.
    if biomes[54]!='minecraft:sulfur_caves' or stacks[46]!='minecraft:sulfur_cave_gradient':
        raise ValueError('Incompatible underground material keys')
    underground=read('rule','overworld/underground')['sequence'][0]
    if underground['if_true']!={'type':'minecraft:biome','biome_is':biomes[54]}:
        raise ValueError('Unexpected underground biome predicate')
    entries=read('rule',underground['then_run'])['sequence']
    checks=[]
    for entry in entries:
        condition_3d=entry['if_true']
        if condition_3d['type']!='minecraft:noise_threshold' or condition_3d['noise']!=stacks[46] or not condition_3d.get('is_3d'):
            raise ValueError('Incompatible cave band material rule')
        checks.append((float_bits(condition_3d['min_threshold']),float_bits(condition_3d['max_threshold']),entry['then_run']['result_state']))
    if checks!=[(float_bits(-.4),float_bits(-.1),'minecraft:cinnabar'),(float_bits(0),float_bits(.4),'minecraft:sulfur'),(float_bits(.4),float_bits(1e30),'minecraft:cinnabar')]:
        raise ValueError('Incompatible cave material thresholds')

    def condition(node, biome):
        if isinstance(node,str):
            return condition(read('condition',node),biome)
        kind = node['type'].removeprefix('minecraft:')
        if kind == 'biome':
            ids = node['biome_is']
            return biome == ids if isinstance(ids,str) else biome in ids
        if kind == 'not':
            value = condition(node['invert'],biome)
            if isinstance(value,bool):
                return not value
            op,*args = value
            return (op ^ 256,*args)
        if kind == 'y_above' or kind == 'water':
            height = node['anchor']['absolute'] if kind == 'y_above' else node['offset']
            return (2 if kind == 'water' else 3,height,node['surface_depth_multiplier'],int(node['add_stone_depth']))
        if kind == 'stone_depth':
            ceiling = node['surface_type'] == 'ceiling'
            if ceiling and (node['offset'] or node['add_surface_depth'] or node['secondary_depth_range']):
                raise ValueError('Need a full ceiling distance for this rule')
            return (4 if ceiling else 5,node['offset'],int(node['add_surface_depth']),node['secondary_depth_range'])
        if kind == 'steep':
            return (6,0,0,0)
        if kind == 'hole':
            return (7,0,0,0)
        if kind == 'noise_threshold':
            return (8,stacks.index(node['noise']),float_bits(node['min_threshold']),float_bits(node['max_threshold']))
        raise ValueError(f'Unsupported material condition {node}')

    def program(node, biome):
        if isinstance(node,str):
            return program(read('rule',node),biome)
        kind = node['type'].removeprefix('minecraft:')
        if kind == 'sequence':
            return [op for child in node['sequence'] for op in program(child,biome)]
        if kind == 'condition':
            test = condition(node['if_true'],biome)
            if test is False:
                return []
            body = program(node['then_run'],biome)
            if test is True or not body:
                return body
            # Relative branch on false, no recursion or stack on the GPU.
            op,*args = test
            return [(op | ((len(body)+1)<<16),*args),*body]
        if kind == 'block':
            state = states.index(node['result_state'])
            return [(0,state,0,0)]
        if kind == 'bandlands':
            return [(1,0,0,0)]
        raise ValueError(f'Unsupported material rule {node}')

    code = [None]*len(biomes)
    spans = {}
    for index,biome in enumerate(biomes):
        body = tuple(program('overworld/surface',biome))
        if body not in spans:
            first = len(code)
            code.extend(body)
            spans[body] = (first,len(code),0,0)
        code[index] = spans[body]
    with (path/'surface-rules.bin').open('wb') as out:
        for op in code:
            out.write(struct.pack('<4i',*op))
