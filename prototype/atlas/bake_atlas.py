"""Bake vanilla blockstate/model faces into a compact 16x16 RGBA8 table."""
import argparse, array, io, json, re, sys, zipfile
from functools import lru_cache
from PIL import Image, ImageChops

FACES = ('east', 'west', 'up', 'down', 'south', 'north')
NORMAL = dict(zip(FACES, ((1,0,0),(-1,0,0),(0,1,0),(0,-1,0),(0,0,1),(0,0,-1))))
UV = {
 'east':((0,0,-1),(0,-1,0)), 'west':((0,0,1),(0,-1,0)),
 'up':((1,0,0),(0,0,1)), 'down':((1,0,0),(0,0,-1)),
 'south':((1,0,0),(0,-1,0)), 'north':((-1,0,0),(0,-1,0))}
GRASS_TINT = (127,178,77)
FOLIAGE_TINT = (89,174,48)
WATER_TINT = (63,118,228)
TILE = 16

def rotate(v, x, y):
    a,b,c = v
    for _ in range((x//90)%4): b,c = c,-b
    for _ in range((y//90)%4): a,c = -c,a
    return a,b,c

def dot(a,b): return sum(x*y for x,y in zip(a,b))

def tint(im, rgb):
    a=im.getchannel('A')
    out=ImageChops.multiply(im.convert('RGB'),Image.new('RGB',im.size,rgb))
    out.putalpha(a)
    return out

def parse_state(s):
    m = re.fullmatch(r"([a-z0-9_:/.-]+)(?:\[(.*)\])?",s)
    if not m: raise ValueError(f"Malformed block state: {s}")
    return m[1], dict(field.split('=', 1) for field in m[2].split(',')) if m[2] else {}

class Assets:
    def __init__(self, jar):
        self.z = zipfile.ZipFile(jar)
        self.names=set(self.z.namelist())

    @staticmethod
    def path(kind, name, ext):
        namespace, _, path = name.rpartition(':')
        return f'assets/{namespace or "minecraft"}/{kind}/{path}.{ext}'

    def get(self, kind, name):
        path=self.path(kind,name,'json')
        return json.loads(self.z.read(path)) if path in self.names else {}

    @lru_cache(None)
    def model(self, name):
        m=self.get('models',name)
        if not m: return {},()
        p=m.get('parent')
        tex,elems=self.model(p) if p else ({},())
        return {**tex,**m.get('textures',{})},m.get('elements',elems)

    @lru_cache(None)
    def tex(self, name):
        if not name: return None
        p=self.path('textures',name,'png')
        if p not in self.names: return None
        im=Image.open(io.BytesIO(self.z.read(p))).convert('RGBA')
        if im.height>im.width and im.height%im.width==0: im=im.crop((0,0,im.width,im.width))
        return im.resize((TILE,TILE),Image.Resampling.NEAREST)

    def variant(self, state):
        name, props=parse_state(state)
        variants=self.get('blockstates',name).get('variants',{})
        candidates=[]
        for key, value in variants.items():
            terms=dict(kv.split('=',1) for kv in key.split(',')) if key else {}
            if any(k in props and props[k] not in v.split('|') for k,v in terms.items()): continue
            # When state is missing, default to vanilla common cube choices.
            preferred={'axis':'y','snowy':'false','waterlogged':'false','facing':'north','lit':'false','stage':'0'}
            preference=sum(preferred.get(k) in v.split('|') for k,v in terms.items() if k not in props)
            present=sum(k in props for k in terms)
            candidates.append(((present,preference,-len(terms)),value))
        if not candidates: return name, None
        v=max(candidates,key=lambda c:c[0])[1]
        return name,v[0] if isinstance(v,list) else v

    @staticmethod
    def resolve(value,textures):
        seen=set()
        while value:
            if isinstance(value,dict):
                value=value.get('sprite')
                continue
            if not isinstance(value,str): return None
            if not value.startswith('#'): return value
            if value in seen: return None
            seen.add(value)
            value=textures.get(value[1:])
        return None

    @staticmethod
    def orient(im, local, target, x, y, rotation, uvlock):
        if rotation: im=im.rotate(-rotation,resample=Image.Resampling.NEAREST)
        if uvlock: return im
        a,b=map(lambda q:rotate(q,x,y),UV[local])
        c,d=UV[target]
        aa,ab,ba,bb=dot(a,c),dot(a,d),dot(b,c),dot(b,d)
        return im.transform(im.size,Image.Transform.AFFINE,
            (aa,ab,TILE*(aa<0 or ab<0),ba,bb,TILE*(ba<0 or bb<0)),Image.Resampling.NEAREST)

    def block(self,state):
        name,v=self.variant(state)
        simple=name.split(':')[-1]
        images=[None]*6
        if simple in ('water','lava'):
            im=self.tex(f'block/{simple}_still')
            if im is not None:
                if simple=='water': im=tint(im,WATER_TINT)
                return [im]*6,'fluid color only'
        source_texture=None
        if v:
            tex,elems=self.model(v['model'])
            source_texture=self.resolve(tex.get('particle'),tex)
            x,y=v.get('x',0),v.get('y',0)
            for e in elems:
                # Take only complete unit-cube faces here. Slabs, fences,
                # cross plants, etc. need actual block-model geometry.
                if e.get('from')!=[0,0,0] or e.get('to')!=[16,16,16] or e.get('rotation'):continue
                for local,f in e.get('faces',{}).items():
                    im=self.tex(self.resolve(f.get('texture'),tex))
                    if im is None: continue
                    if f.get('uv',[0,0,16,16])!=[0,0,16,16]:continue
                    vnorm=rotate(NORMAL[local],x,y)
                    target=next(k for k in FACES if NORMAL[k]==vnorm)
                    if 'tintindex' in f:
                        im=tint(im,FOLIAGE_TINT if '_leaves' in simple else GRASS_TINT)
                    im=self.orient(im,local,target,x,y,f.get('rotation',0),v.get('uvlock',False))
                    i=FACES.index(target)
                    images[i]=im if images[i] is None else Image.alpha_composite(images[i],im)
        if all(im is not None for im in images): return images,'cube'
        ns,_,path=name.rpartition(':')
        direct=f'{ns or "minecraft"}:block/{path}'
        fallback=next((im for im in (self.tex(direct),self.tex(source_texture)) if im is not None),None)
        if fallback is not None: return [im or fallback for im in images],'texture only'
        return images,'flat fallback'

def bake(assets, state_list, path):
    tiles=[b'\0'*(TILE*TILE*4)]
    index={tiles[0]:0}
    table=array.array('I')
    report={}
    for mid,state in enumerate(state_list):
        if state is None or mid==0: table.extend([0]*6);continue
        face_images,reason=assets.block(state)
        report[state]=reason
        for im in face_images:
            raw=im.tobytes() if im else tiles[0]
            i=index.get(raw)
            if i is None:
                i=len(tiles);index[raw]=i;tiles.append(raw)
            table.append(i)
    if sys.byteorder!='little': table.byteswap()
    with open(path,'wb') as f:
        f.write(len(state_list).to_bytes(4,'little'))
        table.tofile(f)
        for t in tiles:f.write(t)
    return len(tiles),report

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('client_jar')
    p.add_argument('materials_json',help='JSON dense array of block state strings; element zero is null or air')
    p.add_argument('output')
    args=p.parse_args()
    with open(args.materials_json,encoding='utf-8') as f:states=json.load(f)
    if not isinstance(states,list) or not states or states[0] not in (None,'minecraft:air','air'):
        p.error('expected dense list starting with null or air')
    tile_count, report=bake(Assets(args.client_jar), states, args.output)
    print(json.dumps({'materials':len(states),'tiles':tile_count,'resolution':TILE,'report':report},indent=2))
if __name__=='__main__':main()
