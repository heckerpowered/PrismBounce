# SPDX-License-Identifier: MIT
from pathlib import Path
import hashlib,json,collections,struct
p=Path(__file__).parent
M=json.loads((p/'inputs-guarded/GUARDED-SOURCE-MANIFEST.json').read_text())
ctx={v['file'].removesuffix('.nvc'):v for v in M}
sha=lambda f:hashlib.file_digest(f.open('rb'),'sha256').hexdigest()
def E(x,ix):
 V=x['vertices_local_pos_uv'];o=x['owner_world_origin']; A=[tuple(a+b for a,b in zip(v,o)) for v in V]
 return [tuple(A[t] for t in ix[i:i+3]) for i in range(0,len(ix),3)]
def boundary_area(points,axis,orientation):
 axes=[j for j in range(3) if j!=axis];A,B=axes
 c=collections.Counter();area=0.;nw=0
 for (p,q,r) in points:
  s=((q[A]-p[A])*(r[B]-p[B])-(q[B]-p[B])*(r[A]-p[A]))*(1 if axis!=1 else -1)*orientation
  nw+=s<=0;area+=s/2
  for u,v in ((p,q),(q,r),(r,p)):
   if u<v:c[(u,v)]+=1
   else:c[(v,u)]-=1
 return {k: v for k,v in c.items() if v},area,nw
def tex_area(x):return sum(v!=0 for v in x)
def endpoint_table(B):
 return sorted([(s,t,n) for (s,t),n in B.items()])
rows=[];S=collections.Counter()
for f in sorted((p/'output-guarded').glob('*.json')):
 d=json.loads(f.read_text()); cap=d['max_triangles'];m=ctx[f.name.removesuffix('.json').removesuffix(f'-{cap}')];assert d['profile']=='strict-repeat'
 q=p/'inputs-guarded'/m['file'];b=q.read_bytes();assert sha(q)==m['sha256'] and d['input_triangles']==m['triangles']
 orig=[z for g in d['groups'] for c in g['clusters'] if c['refined']==-1 for z in c['indices']]
 src=E(d,d['input_indices']);r=E(d,orig)
 key=lambda u:min(u,u[1:]+u[:1],u[2:]+u[:2]);assert collections.Counter(map(key,src))==collections.Counter(map(key,r))
 S[cap,'native_l0_verified']+=1
 rootB,rootA,rootN=boundary_area(src,d['axis'],d['orientation']);assert rootN==0
 qg=[]
 for g in d['groups']:
  a=[i for c in g['clusters'] for i in c['indices']]
  nxt=[i for g2 in d['groups'] for c in g2['clusters'] if c['refined']==g['id'] for i in c['indices']]
  if not nxt:continue
  B0,A0,N0=boundary_area(E(d,a),d['axis'],d['orientation'])
  B1,A1,N1=boundary_area(E(d,nxt),d['axis'],d['orientation'])
  stays=(B0==B1 and A0==A1 and N0==N1==0 and all(xs[d['axis']]==m['plane'] for t in E(d,nxt) for xs in t))
  real=len(nxt)<len(a)
  S[cap,'real_change' if real else 'no_change']+=1
  S[cap,'strict_geometric_pass' if stays else 'strict_geometric_fail']+=1
  AABB=[sorted(pts[j] for vv in E(d,a+nxt) for pts in vv) for j in range(3)]
  qg.append(dict(group=g['id'],source_tris=len(a)//3,candidate_tris=len(nxt)//3,geometry_area_before=A0,geometry_area_after=A1,
   input_unchanged_boundary_edge_chain_count=len(B0),candidate_boundary_edge_chain_count=len(B1),wrong_wind=[N0,N1],chains_exact=B0==B1,geometric_union_exact_certificate=stays,
   world_union_aabb=[list(aa[j] for aa in AABB) for j in (0,-1)],real_reduction=real,sdk_schedule_error=g['simplified']['error']))
 rows.append(dict(file=f.name,output_sha=sha(f),input=m,boundary_signed_chain_initial=endpoint_table(rootB),source_area_m2=rootA,cap=cap,groups=qg))
f=p/'Guarded-Exact-Plane-Union-Smoke.json';f.write_text(json.dumps(dict(scope='Exact same-plane finite oriented 2-chain boundary equality plus positive winding. This certifies geometric multiplicity/union for same planar chart only; keep original tile/triangle tie, material/optics and packed RTX pixel equality gates. No defaults. True replacements use all child clusters whose refined field is the generator; not view-level sum.',results=rows,stats={f'{cap}_{k}':v for (cap,k),v in S.items()}),indent=1)+'\n')
print(sha(f),S)
for row in rows:
 if row['groups']:print(row['file'],row['groups'])
