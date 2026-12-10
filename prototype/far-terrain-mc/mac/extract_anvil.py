"""Read saved 26.3 full chunks, keeping complete block-state names and an explicit known mask."""
import argparse
from functools import lru_cache
import gzip
import io
from pathlib import Path
import struct
import zlib
import numpy as np


class NBT:
    def __init__(self, data):
        self.file = io.BytesIO(data)

    def read(self, fmt):
        size = struct.calcsize(fmt)
        return struct.unpack(fmt, self.file.read(size))[0]

    def string(self):
        return self.file.read(self.read('>H')).decode('utf-8', 'replace')

    def value(self, kind):
        if 1 <= kind <= 6:
            return self.read(('>b', '>h', '>i', '>q', '>f', '>d')[kind-1])
        if kind == 8:
            return self.string()
        if kind == 9:
            child, n = struct.unpack('>bi', self.file.read(5))
            if n < 0:
                raise ValueError('negative NBT list length')
            return [self.value(child) for _ in range(n)]
        if kind == 10:
            compound = {}
            while (child := self.read('>B')):
                key = self.string()
                compound[key] = self.value(child)
            return compound
        if kind in (7, 11, 12):
            n = self.read('>i')
            dtype = {7: 'i1', 11: '>i4', 12: '>u8'}[kind]
            if n < 0:
                raise ValueError('negative NBT array length')
            return np.frombuffer(self.file.read(n*np.dtype(dtype).itemsize), dtype, count=n)
        raise ValueError(f'unsupported NBT tag {kind}')

    def root(self):
        if self.read('>B') != 10:
            raise ValueError('expected an NBT root compound')
        self.string()
        return self.value(10)


@lru_cache(maxsize=8)
def region_data(path):
    return path.read_bytes() if path.exists() else None


def region_chunk(region, cx, cz):
    raw = region_data(region / f'r.{cx//32}.{cz//32}.mca')
    if raw is None:
        return None
    address = 4*((cz % 32)*32 + cx % 32)
    slot = int.from_bytes(raw[address:address+4], 'big')
    if slot == 0:
        return None
    first, sectors = (slot >> 8)*4096, slot & 255
    n, codec = struct.unpack_from('>IB', raw, first)
    if n < 1 or n+4 > 4096*sectors or first+n+4 > len(raw):
        raise ValueError(f'invalid region record at {cx},{cz}')
    payload = raw[first+5:first+4+n]
    if codec & 128:
        payload = (region / f'c.{cx}.{cz}.mcc').read_bytes()
    unpack = {1: gzip.decompress, 2: zlib.decompress, 3: lambda b: b}
    if (codec & 127) not in unpack:
        raise ValueError(f'unsupported Anvil compression {codec & 127}')
    result = NBT(unpack[codec & 127](payload)).root()
    if (result['xPos'], result['zPos']) != (cx, cz):
        raise ValueError(f'wrong chunk in region at {cx},{cz}')
    return result if result.get('Status') == 'minecraft:full' else None


def state_name(item, defaults):
    if isinstance(item, str):
        name, fields = item, {}
    elif 'id' in item:
        name, fields = item['id'], item.get('properties', {})
    elif '' in item:
        name, fields = item[''], {}
    else:
        name, fields = item['Name'], item.get('Properties', {})
    props = defaults[name] | fields
    return name + ('['+','.join(k+'='+v for k, v in sorted(props.items()))+']' if props else '')


def load_colors(source, span):
    with source.open('rb') as f:
        biome_names = {}
        biomes = np.empty((span, span), np.uint16)
        colors = np.empty((3, span, span), np.uint32)
        for cz in range(0, span, 16):
            for cx in range(0, span, 16):
                for dz in range(16):
                    for dx in range(16):
                        size = struct.unpack('>H', f.read(2))[0]
                        name = f.read(size).decode('ascii')
                        z, x = cz+dz, cx+dx
                        biomes[z,x] = biome_names.setdefault(name, len(biome_names))
                        colors[:,z,x] = struct.unpack('>III', f.read(12))
        if f.read(1):
            raise ValueError('biome sidecar has trailing data')
    return dict(biomes=biomes, biome_palette=np.asarray(list(biome_names)), grass_tint=colors[0],
                foliage_tint=colors[1], water_tint=colors[2])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('world', type=Path)
    parser.add_argument('out', type=Path)
    parser.add_argument('x', type=int)
    parser.add_argument('z', type=int)
    parser.add_argument('span', type=int)
    parser.add_argument('--biome-sidecar', type=Path)
    parser.add_argument('--default-states', type=Path, required=True)
    parser.add_argument('--allow-missing', action='store_true')
    args = parser.parse_args()
    if (args.x | args.z | args.span) % 16 or args.span <= 0:
        parser.error('bounds must be chunk-aligned')
    worldgen = NBT(gzip.decompress((args.world / 'data/minecraft/world_gen_settings.dat').read_bytes())).root()
    level = NBT(gzip.decompress((args.world / 'level.dat').read_bytes())).root()['Data']
    if level['Version']['Name'] != '26.3':
        raise ValueError('expected Minecraft 26.3')
    region = args.world / 'dimensions/minecraft/overworld/region'
    defaults = {}
    for text in args.default_states.read_text().splitlines():
        name, _, props = text.partition('[')
        defaults[name] = dict(kv.split('=') for kv in props[:-1].split(',')) if props else {}
    states = {'minecraft:air': 0}
    voxels = np.zeros((384, args.span, args.span), np.uint16)
    valid = np.zeros((args.span, args.span), bool)
    idx = np.arange(4096, dtype=np.uint64)
    for z in range(0, args.span, 16):
        for x in range(0, args.span, 16):
            chunk = region_chunk(region,(args.x+x)//16,(args.z+z)//16)
            if chunk is None:
                continue
            if chunk['DataVersion'] != level['DataVersion']:
                raise ValueError('expected current chunk data version')
            for section in chunk['sections']:
                y = section['Y']*16+64
                if not 0 <= y < 384 or 'block_states' not in section:
                    continue
                block = section['block_states']
                names = [state_name(item, defaults) for item in block['palette']]
                ids = [states.setdefault(name, len(states)) for name in names]
                if len(states) > 65536:
                    raise ValueError('more than 65536 unique states')
                target = voxels[y:y+16, z:z+16, x:x+16]
                if len(ids) == 1:
                    target[:] = ids[0]
                else:
                    bits = max(4, (len(ids)-1).bit_length())
                    per_word = 64//bits
                    words = block['data'].astype(np.uint64)
                    if len(words) != (4096+per_word-1)//per_word:
                        raise ValueError('invalid palette storage length')
                    local = (words[idx//per_word] >> ((idx % per_word)*bits)) & ((1<<bits)-1)
                    target[:] = np.asarray(ids, dtype=np.uint16)[local.reshape(16,16,16)]
            valid[z:z+16,x:x+16] = True
    if not valid.all() and not args.allow_missing:
        raise ValueError(f'missing {np.count_nonzero(~valid)} block columns')
    extra = load_colors(args.biome_sidecar, args.span) if args.biome_sidecar else {}
    seed = worldgen['data']['seed']
    args.out.parent.mkdir(parents=True, exist_ok=True)
    np.savez_compressed(args.out, blocks=voxels, valid=valid, palette=np.asarray(list(states)),
                        origin=np.array([args.x,-64,args.z]), seed=np.int64(seed),
                        version=np.asarray(level['Version']['Name']), **extra)
    print(f'{args.out}: seed={seed}, {len(states)} states, {valid.sum()}/{valid.size} columns')


if __name__ == '__main__':
    main()
