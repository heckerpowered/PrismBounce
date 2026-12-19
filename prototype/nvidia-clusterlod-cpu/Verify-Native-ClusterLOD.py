# SPDX-License-Identifier: MIT
import sys, json,math,hashlib,struct,collections,itertools
from pathlib import Path
r=Path(__file__).parent
manifest=json.loads((r/'inputs/NVC1-SOURCE-MANIFEST.json').read_text())
M={q['fixture']:q for q in manifest['files']}
sha=lambda p:hashlib.file_digest(p.open('rb'),'sha256').hexdigest()
def rot(a):
 return min(tuple(a),tuple(a[1:])+tuple(a[:1]),tuple(a[2:])+tuple(a[:2]))
def triple(a):
 return [tuple(a[i:i+3]) for i in range(0,len(a),3)]
def area(p,q,t):
 e=tuple(b-a for a,b in zip(p,q));f=tuple(b-a for a,b in zip(p,t))
 return .5*math.sqrt(sum((e[j]*f[k]-e[k]*f[j])**2 for j,k in ((1,2),(2,0),(0,1))))
summary=[]
for f in sorted((r/'output').glob('*-128.json')):
 d=json.loads(f.read_text());m=M[f.name.removesuffix(f"-{d['profile']}-128.json")]
 I=r/'inputs'/m['path']; T=I.read_bytes();assert sha(I)==m['sha256'] and len(T)==m['bytes']==d['input_bytes']
 vertices=d['vertices_local_pos_uv'];org=d['owner_world_origin']; world=[tuple(a+b for a,b in zip(p,org)) for p in vertices]
 ii=triple(d['input_indices']);assert len(ii)==m['original_triangles']==d['input_triangles']
 tb=[]
 for j,id in enumerate(ii):
  raw=struct.unpack_from('<15f3I',T,48+72*j);v0=[tuple(raw[i:i+3]) for i in (0,3,6)]
  assert [world[k] for k in id]==v0
  assert [raw[16],raw[17]]==d['input_primitive_ranks'][j] and d['mtl']==raw[15]
  mapped=[tuple(vertices[k][3:]) for k in id];expected=[tuple(raw[i:i+2]) for i in (9,11,13)]
  if d['profile']=='raw':assert mapped==expected
  else:
   d0=[tuple(v-u for v,u in zip(a,b)) for a,b in zip(mapped,expected)]
   assert len(set(d0))==1 and all(float(u).is_integer() for u in d0[0])
 native=collections.Counter();members=collections.defaultdict(list);assert d['renderer_admitted'] is False
 B=d['groups']; assert [q['id'] for q in B]==list(range(len(B)))
 for g in B:
  sid=g['id']
  for c in g['clusters']:
   mesh=triple(c['indices']); assert len(mesh)==c['triangles'];src=c['refined'];
   xyz=[world[i] for i in c['indices']]
   assert [min(v[i] for v in xyz) for i in range(3)]==c['aabb_world_lo'] and [max(v[i] for v in xyz) for i in range(3)]==c['aabb_world_hi']
   if src==-1:native.update(map(rot,mesh))
   else:
    assert 0<=src<sid and B[src]['depth']<g['depth'];members[src].extend(mesh)
 assert native==collections.Counter(map(rot,ii)), f
 pairs=[]
 for g in B:
  n=g['id'];old=[t for c in g['clusters'] for t in triple(c['indices'])];new=members.get(n,[])
  if not new:continue
  e=g['simplified']['error']; assert e < 1e38
  pairs.append(dict(generator=n,depth=g['depth'],upstream_error_m_schedule_only=e,upstream_group_culling_sphere=g['simplified'],input_triangle_count=len(old),output_triangle_count=len(new),
   input_area_m2=sum(area(*(world[id] for id in t)) for t in old),output_area_m2=sum(area(*(world[id] for id in t)) for t in new)))
 summary.append(dict(name=f.name,pbm_sha=manifest['packedSceneSHA'],input_SHA=sha(I),output_SHA=sha(f),vertices=len(vertices),native_input_triangles=len(ii),all_input_triangles_match_level0_family=True,all_indices_owner_uv_provenance_match=True,all_group_backreferences_and_aabbs_good=True,pairs=pairs,levels=d['levels']))
f=r/'Native-CPU-ClusterLOD-Verified-Smoke.json'
f.write_text(json.dumps(dict(scope='Direct compiled upstream candidate+input provenance. Area quantity is a guard, not measured render equal or certified symmetric Hausdorff. Refined family B gathered from all output clusters whose refined==A.group id. Terminal FLT_MAX never treated as an error certificate.',validated=summary),indent=1)+'\n')
print('VALID',len(summary),sha(f))
for q in summary:
 if q['name'] in ('native-opaque-group-1-raw-128.json','native-opaque-group-8-raw-128.json','visible-white-wall-native16-raw-128.json'):
  print(q['name'],q['vertices'],q['native_input_triangles'],q['pairs'],q['output_SHA'])
