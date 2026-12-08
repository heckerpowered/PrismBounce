"""Bake selected vanilla block models to ray-testable textured triangles."""
import argparse
from collections import Counter
import json
import math
from pathlib import Path
import struct
import sys

sys.path.insert(0,str(Path(__file__).resolve().parent.parent/'qa263-block-texture-atlas'))
from bake_atlas import Assets, NORMAL, UV, TILE, dot, parse_state, tint, GRASS_TINT, FOLIAGE_TINT

WORDS_PER_TRIANGLE=17
TRIANGLE=struct.Struct('<15fII')
ALPHA_CUTOUT=1
FIXTURES={'torch','wall_torch','soul_torch','soul_wall_torch','redstone_torch','redstone_wall_torch',
          'lantern','soul_lantern'}
PARTIAL_SUFFIXES=('_slab','_stairs','_wall','_fence','_fence_gate')
DEFAULTS={'axis':'y','facing':'north','half':'bottom','shape':'straight','type':'bottom',
          'up':'true','hanging':'false','lit':'true','open':'false','waterlogged':'false',
          'north':'none','south':'none','east':'none','west':'none'}

def sub(a,b):return tuple(x-y for x,y in zip(a,b))
def add(a,b):return tuple(x+y for x,y in zip(a,b))
def scale(a,s):return tuple(x*s for x in a)
def cross(a,b):return (a[1]*b[2]-a[2]*b[1], a[2]*b[0]-a[0]*b[2], a[0]*b[1]-a[1]*b[0])

def move(p,o,axis,degrees,rescale=False):
    q=list(sub(p,o))
    k='xyz'.index(axis)
    i,j=(k+1)%3,(k+2)%3
    theta=math.radians(degrees); c,s=math.cos(theta),math.sin(theta)
    if abs(c)<1e-12:c=0
    if abs(s)<1e-12:s=0
    x,y=q[i],q[j]
    factor=1/max(abs(c),abs(s)) if rescale else 1
    q[i],q[j]=(x*c-y*s)*factor,(x*s+y*c)*factor
    return add(q,o)

def instance_transform(p, variant):
    # Game's variant x/y rotates the model by the negative stated angle.
    center=(8.,8.,8.)
    return move(move(p,center,'x',-variant.get('x',0)),center,'y',-variant.get('y',0))

def range_on(axis,lo,hi):
    i=next(i for i,x in enumerate(axis) if x)
    return (lo[i],hi[i]) if axis[i]>0 else (-hi[i],-lo[i])

def face_quad(face,lo,hi):
    n=NORMAL[face]
    au,av=UV[face]
    d=range_on(n,lo,hi)[1]
    a,b=range_on(au,lo,hi)
    c,e=range_on(av,lo,hi)
    quad=[add(scale(n,d),add(scale(au,u),scale(av,v))) for u,v in ((a,c),(b,c),(b,e),(a,e))]
    return quad

def pixel(face,point):
    a,b=UV[face]
    return tuple((dot(axis,point)+16*(sum(axis)<0))/16 for axis in (a,b))

def element_transform(p,e):
    r=e.get('rotation')
    if not r:return p
    if 'axis' in r:return move(p,r['origin'],r['axis'],r['angle'],r.get('rescale',False))
    return p

def uvcoords(quad,face,f):
    if 'uv' in f:
        u0,v0,u1,v1=(c/16 for c in f['uv'])
        uv=[(u0,v0),(u1,v0),(u1,v1),(u0,v1)]
    else:
        uv=[pixel(face,p) for p in quad]
    rot=(f.get('rotation',0)//90)%4
    return [uv[(i-rot)%4] for i in range(4)]

def choose(value):return value[0] if isinstance(value,list) and value else value

def matches(cond,props):
    if not cond:return True
    if 'OR' in cond:return any(matches(c,props) for c in cond['OR'])
    if 'AND' in cond:return all(matches(c,props) for c in cond['AND'])
    for k,v in cond.items():
        wanted=str(v).lower()
        choices=wanted.removeprefix('!').split('|')
        truth=props.get(k,DEFAULTS.get(k,'false')) in choices
        if truth==(wanted.startswith('!')):return False
    return True

def model_instances(assets,state):
    name,props=parse_state(state)
    document=assets.get('blockstates',name)
    parts=document.get('multipart')
    if parts is not None:
        return name,[choose(p['apply']) for p in parts if matches(p.get('when'),props)]
    _,variant=assets.variant(state)
    return name,[variant] if variant else []

class ModelBaker:
    def __init__(self,assets):
        self.assets=assets
        self.tiles=[bytes(4*TILE*TILE)]
        self.tile_flags=[0]
        self.tile_lookup={self.tiles[0]:0}
        self.tris=[]
        self.directory=[]

    def tile(self,sprite,tint_rgb):
        im=self.assets.tex(sprite)
        if im is None:return 0,0
        if tint_rgb:im=tint(im,tint_rgb)
        raw=im.tobytes()
        i=self.tile_lookup.get(raw)
        if i is None:
            i=len(self.tiles)
            self.tile_lookup[raw]=i
            self.tiles.append(raw)
            self.tile_flags.append(ALPHA_CUTOUT if im.getchannel('A').getextrema()[0]<128 else 0)
        return i,self.tile_flags[i]

    def block(self,state):
        start=len(self.tris)
        if not state:
            self.directory.append((start,0))
            return 'fallback'
        name,variants=model_instances(self.assets,state)
        simple=name.split(':')[-1]
        if simple not in FIXTURES and not simple.endswith(PARTIAL_SUFFIXES):
            self.directory.append((start,0))
            return 'fallback'
        for variant in variants:
            if not variant:continue
            tex,elements=self.assets.model(variant['model'])
            for e in elements:
                lo=e['from'];hi=e['to']
                if e.get('rotation') and 'axis' not in e['rotation']:continue
                for face,f in e.get('faces',{}).items():
                    coords=face_quad(face,lo,hi)
                    uvs=uvcoords(coords,face,f)
                    coords=[instance_transform(element_transform(p,e),variant) for p in coords]
                    if variant.get('uvlock') and not e.get('rotation') and 'uv' not in f:
                        nx=instance_transform(add((8,8,8),NORMAL[face]),variant)
                        world_face=next(k for k,v in NORMAL.items() if sub(nx,(8,8,8))==v)
                        q=coords
                        uvs=uvcoords(q,world_face,f)
                    coords=[scale(p,1/16) for p in coords]
                    tint_rgb=None
                    if 'tintindex' in f:tint_rgb=FOLIAGE_TINT if '_leaves' in simple else GRASS_TINT
                    tile,flags=self.tile(self.assets.resolve(f.get('texture'),tex),tint_rgb)
                    for indexes in ((0,2,1),(0,3,2)):
                        a,b,c=[coords[i] for i in indexes]
                        n=cross(sub(b,a),sub(c,a))
                        if dot(n,n)<1e-18:continue
                        uv=tuple(uvs[i] for i in indexes)
                        self.tris.append((a,b,c,uv,tile,flags))
        count=len(self.tris)-start
        self.directory.append((start,count))
        return 'geometry' if count else 'fallback'

    def write(self,path):
        words=2+2*len(self.directory)+WORDS_PER_TRIANGLE*len(self.tris)
        with open(path,'wb') as f:
            f.write(struct.pack('<II',len(self.directory),words))
            for a,b in self.directory:f.write(struct.pack('<II',a,b))
            for a,b,c,uv,tile,flags in self.tris:
                f.write(TRIANGLE.pack(*a,*b,*c,*uv[0],*uv[1],*uv[2],tile,flags))
            for t in self.tiles:f.write(t)

def intersect_cpu(triangles,tiles,origin,direction,lo=0,hi=99,alpha=True):
    best=None
    for a,b,c,uv,tile,flags in triangles:
        v,w=sub(b,a),sub(c,a)
        q=cross(direction,w)
        det=dot(v,q)
        if abs(det)<1e-9:continue
        s=sub(origin,a); j=dot(s,q)/det
        r=cross(s,v);k=dot(direction,r)/det
        if min(j,k,1-j-k)<-1e-8:continue
        t=dot(w,r)/det
        if not lo<=t<=hi:continue
        uvs=tuple(uv[0][i]*(1-j-k)+uv[1][i]*j+uv[2][i]*k for i in range(2))
        x,y=(min(15,max(0,int(math.floor(c*16)))) for c in uvs)
        if alpha and flags&1 and tiles[tile][4*(x+16*y)+3]<128:continue
        hi=t
        best=(t,uvs,tile)
    return best

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('client_jar')
    p.add_argument('materials_json')
    p.add_argument('output')
    args=p.parse_args()
    states=json.loads(Path(args.materials_json).read_text(encoding='utf-8-sig'))
    if not isinstance(states,list) or not states or states[0] not in (None,'air','minecraft:air'):
        p.error('expected dense list beginning with air or null')
    baker=ModelBaker(Assets(args.client_jar))
    report=Counter(baker.block(s) for s in states)
    baker.write(args.output)
    print(json.dumps({'materials':len(states),'triangles':len(baker.tris),'tiles':len(baker.tiles),
                      'coverage':dict(report)},indent=2))
if __name__=='__main__':main()
