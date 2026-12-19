"""Read static template dimensions, connectors and weights from the game jar."""
import gzip
import json
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[3]))
from extract_anvil import NBT


def template(source, name):
    key = name.removeprefix('minecraft:')
    return NBT(gzip.decompress(source.read('data/minecraft/structure/'+key+'.nbt'))).root()


def compile_city(output, source, biomes):
    def worldgen(key):
        return json.loads(source.read('data/minecraft/worldgen/'+key+'.json'))

    placement = worldgen('structure_set/ancient_cities')['placement']
    structure = worldgen('structure/ancient_city')
    if structure['use_expansion_hack'] or structure['terrain_adaptation'] != 'beard_box' or placement['spacing'] != 24 or placement['separation'] != 8:
        raise ValueError('Unsupported ancient city placement')
    biome_filter = json.loads(source.read('data/minecraft/tags/worldgen/biome/has_structure/ancient_city.json'))
    if biome_filter['values'] != ['minecraft:deep_dark']:
        raise ValueError('Unsupported ancient city biomes')

    # Entries reference int4 rows. Each pool has one header followed by
    # its draws in resource order, including repeated weights. An empty
    # draw terminates the search for that connector.
    root = structure['start_pool']
    pools = ['minecraft:empty',root]
    names = [None,structure['start_jigsaw_name']]
    directions = ['east','south','west','north','up','down']
    table = [(structure['start_height']['absolute'],structure['size'],structure['max_distance_from_center'],biomes.index('minecraft:deep_dark'))]
    table.append([placement['salt'],0,0,0])
    pool_rows = {}
    pieces = {}

    def symbol(key):
        if key not in names:
            names.append(key)
        return names.index(key)

    def piece(entry):
        kind = entry['element_type']
        if kind == 'minecraft:empty_pool_element':
            return 0
        if entry['projection'] != 'rigid':
            raise ValueError('Only rigid structure projections are supported')
        key = json.dumps(entry,sort_keys=True)
        if key in pieces:
            return pieces[key]
        offset = pieces[key] = len(table)
        if kind == 'minecraft:feature_pool_element':
            table.extend([(1,1,1,1),(0,0,0,5),(0,0,0,0)])
            return offset
        children = entry['elements'] if kind == 'minecraft:list_pool_element' else [entry]
        if any(e['element_type']!='minecraft:single_pool_element' for e in children):
            raise ValueError(f'Unsupported structure element {kind}')
        try:
            templates = [template(source,e['location']) for e in children]
        except KeyError:
            # getOrCreate supplies a template with no connectors for a
            # missing resource. It still participates in rotation shuffles.
            if len(children)!=1 or children[0]['location']!='minecraft:ancient_city/walls/intact_horizontal_wall_stairs_5':
                raise
            table.append((0,0,0,0))
            return offset
        size = [max(t['size'][i] for t in templates) for i in range(3)]
        first = templates[0]
        links = [b for b in first['blocks'] if b.get('nbt',{}).get('id')=='minecraft:jigsaw']
        if len(links)>8:
            raise ValueError('Too many city connectors')
        table.append((*size,len(links)))
        for b in sorted(links,key=lambda b:tuple(b['pos'][i] for i in (1,0,2))):
            data = b['nbt']
            if data.get('joint')!='rollable' or data.get('selection_priority',0) or data.get('placement_priority',0):
                raise ValueError('Expected unprioritized rollable city connectors')
            front = first['palette'][b['state']]['properties']['orientation'].split('_')[0]
            if data['pool'] not in pools:
                pools.append(data['pool'])
            table.append((*b['pos'],directions.index(front)))
            table.append([symbol(data['name']),symbol(data['target']),data['pool'],0])
        return offset

    # pool rows are resolved after discovering all referenced templates.
    for name in pools:
        if name=='minecraft:empty':
            pool_rows[name] = 0
            continue
        pool = worldgen('template_pool/'+name.removeprefix('minecraft:'))
        if pool['fallback']!='minecraft:empty':
            raise ValueError('Unsupported nonempty city fallback pool')
        draws = [piece(e['element']) for e in pool['elements'] for _ in range(e['weight'])]
        if len(draws)>48:
            raise ValueError('Too many weighted city draws')
        pool_rows[name] = len(table)
        table.append((len(draws),0,0,0))
        table.extend((i,0,0,0) for i in draws)
    for row in table:
        if isinstance(row[2],str):
            row[2] = pool_rows[row[2]]
    table[1][1] = pool_rows[root]
    np.array(table,dtype='<i4').tofile(output/'city-pools.bin')


def compile_structures(output, source, biomes):
    def read(key):
        return json.loads(source.read('data/minecraft/'+key+'.json'))

    def members(tag):
        for name in read('tags/worldgen/biome/'+tag.removeprefix('#minecraft:'))['values']:
            if name.startswith('#'):
                yield from members(name)
            else:
                yield name

    def biome_mask(tag):
        mask = [0,0,0,0]
        for key in members(tag):
            index = biomes.index(key)
            mask[index//32] |= 1<<(index%32)
        return mask

    placement = read('worldgen/structure_set/ocean_monuments')['placement']
    if placement.get('spread_type')!='triangular' or placement['separation']<4:
        raise ValueError('Expected disjoint triangular monument placements')
    shell = (output/'monument-shell.bin').read_bytes()
    if len(shell)!=68*68*27:
        raise ValueError('Invalid ocean monument exterior')
    tags = [read('worldgen/structure/monument')['biomes'], '#minecraft:required_ocean_monument_surrounding']
    header = [(placement['spacing'],placement['separation'],placement['salt'],0), *map(biome_mask,tags)]
    (output/'monument.bin').write_bytes(np.array(header,dtype='<u4').tobytes()+shell)

    indices = {name:int(step)*10000+int(index) for line in (output/'structure-indices.txt').read_text().splitlines() for step,index,name in [line.split()]}
    mines=read('worldgen/structure_set/mineshafts')
    types=['mineshaft','mineshaft_mesa']
    if mines['structures']!=[{'structure':'minecraft:'+name,'weight':1} for name in types]:
        raise ValueError('Unexpected mineshaft types')
    placement=mines['placement']
    if placement['frequency_reduction_method']!='legacy_type_3' or placement['spacing']!=1 or placement['separation']:
        raise ValueError('Unsupported mineshaft frequency reducer')
    # The legacy reducer compares a 53-bit random fraction with a float.
    threshold=int(np.ceil(float(np.float32(placement['frequency']))*2**53))
    selectors=[indices['minecraft:'+name] for name in types]
    masks=[biome_mask(read('worldgen/structure/'+name)['biomes']) for name in types]
    mask=biome_mask('#minecraft:mineshaft_blocking')
    np.array([[threshold&0xffffffff,threshold>>32,*selectors],*masks,mask],'<u4').tofile(output/'mines.bin')

    from region_templates import compile_shipwrecks
    wrecks=read('worldgen/structure_set/shipwrecks')
    types=['minecraft:shipwreck','minecraft:shipwreck_beached']
    if wrecks['structures']!=[{'structure':name,'weight':1} for name in types]:
        raise ValueError('Unsupported wreck selection')
    masks=[biome_mask(read('worldgen/structure/'+name.split(':')[1])['biomes']) for name in types]
    if any(a&b for a,b in zip(*masks)):
        raise ValueError('The wreck placement resolver requires disjoint biome tags')
    compile_shipwrecks(output,source,wrecks['placement'],masks,indices[types[1]])

    states = (output/'region-states.txt').read_text().splitlines()
    data = read('worldgen/structure_set/ruined_portals')
    place = data['placement']
    if len(data['structures'])!=7 or any(item['weight']!=1 for item in data['structures']):
        raise ValueError('Incompatible ruined portal structure set')
    rows = [(place['spacing'],place['separation'],place['salt'],len(data['structures']))]
    rows.extend([None]*13)
    placements = ['on_land_surface','on_ocean_floor','underground','in_mountain','partly_buried','in_nether']
    for item in data['structures']:
        name = item['structure']
        rule = read('worldgen/structure/'+name.removeprefix('minecraft:'))
        mask = biome_mask(rule['biomes'])[:3]
        values = rule['setups']
        if len(values)>2 or values[0]['weight']!=values[-1]['weight']:
            raise ValueError('Unsupported portal setup distribution')
        flags = int(values[0]['can_be_cold'])+2*int(values[0]['overgrown'])+4*int(values[0]['vines'])
        rows.append((placements.index(values[0]['placement']),placements.index(values[-1]['placement']),flags,indices[name]))
        rows.append((*mask,round(values[0]['mossiness']*100)))
    from region_templates import template_ids, compile_stairs
    _,ids=template_ids(output)
    compile_stairs(output,ids)
    compile_well(output,source,states,ids)
    # Pile models have identical physical predicates. Their visible state
    # (including hay axis and lantern emission) still uses the stock model.
    pile=[ids['minecraft:hay_block[axis='+axis+']'][0]&16383 for axis in 'xyz']
    pile.append(ids['minecraft:jack_o_lantern'][0]&16383)
    physical=states.index('minecraft:pumpkin')
    placement=np.fromfile(output/'region-placement.be','>u2')
    growth=np.fromfile(output/'region-growth.bin','u1')
    if any(placement[i]!=placement[physical] or growth[i]!=growth[physical] for i in pile):
        raise ValueError('Pile blocks no longer share their movement and growth predicates')
    np.array([*pile,ids['minecraft:dirt_path'][0]&16383],'<u2').tofile(output/'pile-models.bin')
    from region_templates import compile_igloo, compile_jungle_temple
    igloo=read('worldgen/structure_set/igloos')
    if igloo['structures']!=[{'structure':'minecraft:igloo','weight':1}]:
        raise ValueError('Unsupported igloo selection')
    compile_igloo(output,source,ids,igloo['placement'],biome_mask(read('worldgen/structure/igloo')['biomes']))
    temple=read('worldgen/structure_set/jungle_temples')
    if temple['structures']!=[{'structure':'minecraft:jungle_pyramid','weight':1}]:
        raise ValueError('Unsupported jungle temple selection')
    mask=biome_mask(read('worldgen/structure/jungle_pyramid')['biomes'])
    compile_jungle_temple(output,ids,temple['placement'],mask,indices['minecraft:jungle_pyramid'])
    for material in ('stone_brick_stairs','mossy_stone_brick_stairs'):
        for half in ('top','bottom'):
            key=f'minecraft:{material}[facing=north,half={half},shape=straight,waterlogged=false]'
            rows.append([model&16383 for model in ids[key]])
    for i in range(1,14):
        name = f'portal_{i}' if i<=10 else f'giant_portal_{i-10}'
        prefab = template(source,'ruined_portal/'+name)
        if max(prefab['size'][::2])>16:
            raise ValueError('Portal template exceeds the adjacent chunk neighborhood')
        rows[i] = (*prefab['size'],len(rows))
        rows.append((len(prefab['blocks']),0,0,0))
        for block in prefab['blocks']:
            state = prefab['palette'][block['state']]
            material = state['id']
            if material=='minecraft:chest':
                # The block entity is drawn separately. Its loot seed uses
                # the placement stream even when the chest is out of view.
                code = -1
            elif material=='minecraft:jigsaw':
                code = -2-states.index(block['nbt']['final_state'])
            else:
                code = states.index(material)
                if material=='minecraft:stone_brick_stairs':
                    prop=state['properties']
                    facing=['north','east','south','west'].index(prop['facing'])
                    code |= (facing+4*int(prop['half']=='bottom'))<<8
                if material.endswith('_slab'):
                    code += ['top','bottom','double'].index(state['properties']['type'])
            rows.append((*block['pos'],code))
    np.array(rows,dtype='<i8').astype('<i4').tofile(output/'portal-templates.bin')


def compile_well(output,source,states,ids):
    """Retain the template's explicit air cells separately from absent cells."""
    from region_templates import state_text
    data=template(source,'desert_well/well')
    sand=template(source,'desert_well/suspicious_sand')
    if data['size']!=[5,7,5] or sand['size']!=[1,1,1]:
        raise ValueError('Unexpected desert well dimensions')
    special=ids[state_text(sand['palette'][sand['blocks'][0]['state']])][0]
    # The sand class has its own growth predicate. It can be decoded
    # without a structure stamp, even below the compact surface window.
    kind=special>>14
    if kind<=states.index('minecraft:glow_lichen') or any(v!=special for row in ids.values() for v in row if v>>14==kind):
        raise ValueError('Ambiguous suspicious sand material')
    slab=ids['minecraft:sandstone_slab[type=bottom,waterlogged=false]'][0]&16383
    placeholder=states.index('minecraft:smooth_stone_slab')+1
    for file,dtype in [('region-placement.be','>u2'),('region-growth.bin','u1')]:
        pred=np.fromfile(output/file,dtype)
        if pred[slab]!=pred[placeholder]:
            raise ValueError('Well and smooth slabs have different predicates')
    cells=np.full((7,5,5),255,'u1')
    for b in data['blocks']:
        x,y,z=b['pos']
        mapping=ids[state_text(data['palette'][b['state']])]
        state=mapping[0]&16383
        if state!=slab and state>states.index('minecraft:glow_lichen') or len(set(mapping))!=1:
            raise ValueError('Unhandled well material or orientation')
        cells[y,z,x]=placeholder if state==slab else state
    if not np.array_equal(cells,np.rot90(cells,axes=(1,2))):
        raise ValueError('Expected rotationally symmetric desert well')
    with (output/'well.bin').open('wb') as f:
        np.array([kind,special&16383,slab],'<u2').tofile(f)
        cells.tofile(f)


def compile_jigsaws(output, source, biomes, structure_set, prefix):
    """Compile rotation-independent connectors and weighted draw lists, never a layout."""
    def load(key):
        return json.loads(source.read('data/minecraft/'+key+'.json'))

    from region_templates import compile_blocks
    indices = {name:int(step)*10000+int(index) for line in (output/'structure-indices.txt').read_text().splitlines() for step,index,name in [line.split()]}
    # Positive tags identify placed features. Negative tags point to the
    # positions at which template placement consumes a container loot seed.
    features = ('oak','spruce','pine','acacia','flower_plain','patch_taiga_grass','patch_berry_bush','pile_hay','pile_snow','pile_ice','pile_pumpkin','pile_melon','patch_cactus',
                'birch','fancy_oak','birch_bees_002','fancy_oak_bees_002','super_birch_bees_0002','cherry','cherry_bees_005',
                'mega_pine','mega_spruce','spruce_on_snow','pale_oak','red_poplar','orange_poplar','yellow_poplar',
                'jungle_tree','mega_jungle_tree','bamboo_in_structure')
    entry = load('worldgen/structure_set/'+structure_set)
    spread = entry['placement']
    styles = entry['structures']
    outpost = structure_set=='pillager_outposts'
    if outpost:
        zone = spread['exclusion_zone']
        if spread['frequency_reduction_method']!='legacy_type_1' or zone['other_set']!='minecraft:villages' or len(styles)!=1:
            raise ValueError('Unsupported outpost placement')
        other = load('worldgen/structure_set/villages')['placement']
        if other.get('spread_type','linear')!='linear' or 'frequency' in other:
            raise ValueError('Unexpected village exclusion distribution')
    def biome_members(tag):
        for value in load('tags/worldgen/biome/'+tag)['values']:
            if value.startswith('#'):
                yield from biome_members(value.removeprefix('#minecraft:'))
            else:
                yield biomes.index(value)
    if len(styles)>24 or any(x['weight']!=1 for x in styles):
        raise ValueError('Expected up to 24 equally weighted jigsaw styles')
    table = [[spread['spacing'],spread['separation'],spread['salt'],len(styles)], None]
    roots = []
    masks = []
    for item in styles:
        kind = item['structure'].removeprefix('minecraft:')
        config = load('worldgen/structure/'+kind)
        buried = config['terrain_adaptation']=='bury'
        expanded = config['use_expansion_hack']
        if buried==expanded or config['terrain_adaptation'] not in ('bury','beard_thin') or config['project_start_to_heightmap']!='WORLD_SURFACE_WG':
            raise ValueError('Unsupported jigsaw projection')
        if table[1] is None:
            table[1] = [config['size'],config['max_distance_from_center'],0,0]
        if table[1][:2]!=[config['size'],config['max_distance_from_center']]:
            raise ValueError('Inconsistent village depth or placement radius')
        tag = config['biomes'].removeprefix('#minecraft:')
        admitted = list(biome_members(tag))
        roots.append(config['start_pool'])
        height = config['start_height']['absolute']
        if buried or outpost:
            if (height>=0 if buried else height!=0):
                raise ValueError('Unexpected masked jigsaw projection')
            mask = [0,0,0,0]
            for i in admitted:
                mask[i//32] |= 1<<(i%32)
            # A negative slot points to a mask. Height distinguishes a
            # buried site from a surface site with exclusion rules.
            # Keep the two direct biome IDs in existing village tables.
            slot = 2+len(styles)+len(masks)
            masks.append(mask)
            table.append([config['start_pool'],-slot,height,indices[item['structure']]])
        else:
            if height or not 1<=len(admitted)<=2:
                raise ValueError('Expected one or two village biomes at surface height')
            table.append([config['start_pool'],admitted[0],admitted[-1],indices[item['structure']]])
    if masks and len(masks)!=len(styles):
        raise ValueError('Mixed jigsaw projections in one structure set')
    table.extend(masks)
    if outpost:
        table.append([other['spacing'],other['separation'],other['salt'],zone['chunk_count']])
        table.append([int(np.float32(1)/np.float32(spread['frequency'])),0,0,0])

    faces = ['east','south','west','north','up','down']
    offsets = [(1,0,0),(0,0,1),(-1,0,0),(0,0,-1),(0,1,0),(0,-1,0)]
    symbols = {None:0}
    pools = dict.fromkeys(roots)
    templates = {}
    expansion = {}

    def symbol(name):
        return symbols.setdefault(name,len(symbols))

    def piece(element):
        kind = element['element_type']
        if kind=='minecraft:empty_pool_element':
            return 0
        rigid = int(element['projection']=='rigid')
        if kind=='minecraft:feature_pool_element':
            row = len(table)
            feature = element['feature'].removeprefix('minecraft:').removesuffix('_checked')
            if feature not in features:
                raise ValueError('Unsupported jigsaw feature '+feature)
            kind = 1+features.index(feature)
            table.extend([[1,1,1,1],[rigid,0,0,kind],[0,0,0,5],[0,0,0,1]])
            return row
        overlay = None
        if kind=='minecraft:list_pool_element':
            # ListPoolElement takes connectors only from the first part.
            # Collision and adaptation use the union of both boxes.
            element,extra = element['elements']
            kind = element['element_type']
            stage, = load('worldgen/processor_list/'+extra['processors'].removeprefix('minecraft:'))['processors']
            if not rigid or extra['projection']!='rigid' or extra['element_type']!=kind or set(stage)!={'processor_type','integrity'} or stage['processor_type']!='minecraft:block_rot':
                raise ValueError('Unsupported layered template')
            overlay = extra['location'],stage['integrity']
        if kind!=('minecraft:single_pool_element' if buried else 'minecraft:legacy_single_pool_element'):
            raise ValueError('Unsupported jigsaw template '+kind)
        name = element['location']
        processor = element.get('processors')
        if overlay and processor!={'processors':[]}:
            raise ValueError('Expected an unprocessed base for the rot overlay')
        key = name,rigid,processor if isinstance(processor,str) else overlay
        if key in templates:
            return templates[key]
        data = template(source,name)
        links = [b for b in data['blocks'] if b.get('nbt',{}).get('id')=='minecraft:jigsaw']
        if len(links)>32:
            raise ValueError('Too many village connectors')
        row = templates[key] = len(table)
        size = data['size']
        if overlay:
            top = template(source,overlay[0])['size']
            if size[::2]!=top[::2]:
                raise ValueError('Mismatched horizontal template bounds')
            size = [size[0],max(size[1],top[1]),size[2]]
        table.extend([[*size,len(links)],[rigid,0,0,0]])
        for link in sorted(links,key=lambda x:tuple(x['pos'][i] for i in (1,0,2))):
            meta = link['nbt']
            if meta.get('selection_priority',0) or meta.get('placement_priority',0):
                raise ValueError('Village uses prioritized jigsaws')
            facing = data['palette'][link['state']]['properties']['orientation']
            front,up = map(faces.index,facing.split('_'))
            target = meta['pool']
            if target!='minecraft:empty':
                pools.setdefault(target,None)
                if expanded and data['size'][1]<=16 and all(0<=v+d<limit for v,d,limit in zip(link['pos'],offsets[front],data['size'])):
                    expansion.setdefault(row,set()).add(target)
            table.append([*link['pos'],front])
            table.append([symbol(meta['name']),symbol(meta['target']),target,up if meta['joint']=='aligned' else -1-up])
        containers = [b['pos'] for b in data['blocks'] if 'LootTable' in b.get('nbt',{})]
        if containers:
            table[row+1][3] = -len(table)
            table.append([len(containers),0,0,0])
            table.extend([*pos,0] for pos in containers)
        return row

    pools['minecraft:empty'] = 0
    # Discover fallback pools and target pools transitively. Their row numbers
    # depend only on this registry, including the order of weighted duplicates.
    while any(v is None for v in pools.values()):
        name = next(k for k,v in pools.items() if v is None)
        pool = load('worldgen/template_pool/'+name.removeprefix('minecraft:'))
        fallback = pool['fallback']
        pools.setdefault(fallback,None)
        draws = [piece(e['element']) for e in pool['elements'] for _ in range(e['weight'])]
        if len(draws)>512:
            raise ValueError('Too many village pool entries')
        pools[name] = len(table)
        table.append([len(draws),fallback,max((table[i][1] for i in draws if i),default=0),0])
        table.extend([i,0,0,0] for i in draws)
    for row in table:
        for k,v in enumerate(row):
            if isinstance(v,str):
                row[k] = pools[v]
    for row,targets in expansion.items():
        for name in sorted(targets):
            header = table[pools[name]]
            fallback = table[header[1]][2] if header[1] else 0
            table[row+1][1] = max(table[row+1][1],header[2],fallback)
    # A fully rigid set never calls the terrain sampler.
    needs_surface = any(not key[1] for key in templates)
    # Road heights use knots spaced four blocks apart around the start
    # chunk. The root center moves when its template rotates.
    offset = 0
    for name in roots:
        root = pools[name]
        for draw in table[root+1:root+1+table[root][0]]:
            width,_,length,_ = table[draw[0]]
            offset = max(offset,width//2,length//2)
    reach = table[1][1]+offset
    table[1][2:] = [reach//4+1,(reach+27)//16]
    if not needs_surface:
        table[1][2] = 0
    block_offsets = compile_blocks(output,source,templates,prefix,buried)
    for row,offset in block_offsets.items():
        table[row+1][2] = offset
    np.array(table,dtype='<i8').astype('<i4').tofile(output/(prefix+'-pools.bin'))
    with (output/(prefix+'-templates.txt')).open('w') as out:
        for (key,rigid,_),row in templates.items():
            print(row,rigid,key,file=out)
