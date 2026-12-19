"""Expand the original world's persisted light nibble arrays before the section compiler reads them."""
import gzip,struct,sys,json
from pathlib import Path
import numpy as np
sys.path.insert(0,str(Path(__file__).resolve().parents[3]))
from extract_anvil import region_chunk
def generate(name):
 world=Path(name).resolve()
 sections=np.loadtxt(world/'bake.txt',dtype=int)//16
 by={}
 for x,y,z in sections:
  for dz in (-1,0,1):
   for dx in (-1,0,1):by.setdefault((int(x)+dx,int(z)+dz),set()).update((int(y)-1,int(y),int(y)+1))
 with gzip.open(world/'light.bin.gz','wb',compresslevel=1) as out:
  out.write(struct.pack('>I',sum(map(len,by.values()))))
  for (x,z),ys in sorted(by.items()):
   raw=region_chunk(world/'world/dimensions/minecraft/overworld/region',x,z);assert raw is not None,(x,z)
   layers={s['Y']:s for s in raw['sections']}
   for y in sorted(ys):
    out.write(struct.pack('>iii',x,y,z))
    for tag in ('BlockLight','SkyLight'):
     b=layers.get(y,{}).get(tag)
     if b is None and tag=='SkyLight':
      upper=next((layers[k][tag] for k in sorted(layers) if k>y and tag in layers[k]),None)
      if upper is not None:b=bytes(upper[:128])*16
     if b is None:b=bytes([255 if tag=='SkyLight' else 0])*2048
     b=bytes(b);assert len(b)==2048
     if b.count(b[:1])==len(b) and (b[0]>>4)==(b[0]&15):out.write(bytes([b[0]&15]))
     else:out.write(b'\xff'+b)
for n in sys.argv[1:]:generate(n)
