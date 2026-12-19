# SPDX-License-Identifier: MIT
import collections,hashlib,json,struct
from pathlib import Path
p=Path(__file__).parent; src=p/'inputs'; out=p/'inputs-guarded';out.mkdir(exist_ok=True)
app=[]
for f in sorted(src.glob('*.nvc')):
 B=f.read_bytes();h=list(struct.unpack_from('<4sI3iIbb2x4iI',B)); plane=collections.defaultdict(list); axis=h[6]
 for i in range(h[1]):
  block=B[48+72*i:48+72*(i+1)];t=struct.unpack('<15f3I',block)
  assert t[axis]==t[3+axis]==t[6+axis]
  v=[tuple(t[k:k+3]) for k in (0,3,6)]
  plane[t[axis]].append((block,v))
 for k,G in sorted(plane.items()):
  E=collections.defaultdict(list)
  for i,(_,tri) in enumerate(G):
   for u,v in zip(tri,tri[1:]+tri[:1]):E[tuple(sorted((u,v)))].append(i)
  adj=collections.defaultdict(set)
  for xx in E.values():
   for u0 in xx:adj[u0].update(xx)
  todo=set(range(len(G))); k1=0
  while todo:
   Q={min(todo)};batch=list(Q)
   for t0 in batch:
    for z in sorted(adj[t0]-Q):Q.add(z);batch.append(z)
   todo-=Q
   if len(Q)<8:continue
   x=list(h);x[1]=len(Q); payload=struct.pack('<4sI3iIbb2x4iI',*x)+b''.join(G[i][0] for i in sorted(Q))
   name=f'{f.stem}-plane{int(k)}-component{k1}.nvc';(out/name).write_bytes(payload)
   k1+=1;app.append(dict(file=name,sha256=hashlib.sha256(payload).hexdigest(),source_input_file=f.name,source_sha256=hashlib.sha256(B).hexdigest(),axis=axis,plane=k,triangles=len(Q),source_local_primitive_ordinals=sorted(Q)))
(out/'GUARDED-SOURCE-MANIFEST.json').write_text(json.dumps(app,indent=1)+'\n')
print(len(app),[(v['file'],v['triangles']) for v in sorted(app,key=lambda v:-v['triangles'])[:9]])
