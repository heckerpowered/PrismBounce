"""Build hash-bound hardware ray metadata for a private native scene directory."""
from pathlib import Path
import argparse
import hashlib
import json
import shutil
import struct
import subprocess
import sys
import tempfile

HERE=Path(__file__).resolve().parent
sys.path.insert(0,str(HERE.parent/'native-section'))
from section_mesh import section_triangles,bvh

def generate(args):
    root=args.capture.resolve()
    scene=args.scene.resolve()
    paths=sorted(root.rglob('capture.json'))
    if not paths:raise ValueError('No capture.json packets')
    ref_mesh=scene/'geometry.pbm'
    ref_mat=scene/'materials.mtl'
    manifest=scene/'ray-layout.properties'
    if manifest.exists() or any((scene/p).exists() for p in ('sections.pbs','contacts.pbc','draw-ranks.pbr','native-opacity.bin')):
        raise FileExistsError('Use a clean scene copy; existing ray metadata will not be overwritten')
    source=[]
    rank={}
    owner={}
    for packet in paths:
        c=json.loads(packet.read_text(encoding='utf-8-sig'))
        origin=tuple(c['sectionOrigin'])
        if len(origin)!=3 or any(p%16!=0 for p in origin):raise ValueError('Invalid compiled section origin')
        c['draws']=[d for d in c['draws'] if d['kind']=='block']
        for tri in section_triangles(c):
            rank[id(tri)]=len(source)
            owner[id(tri)]=tuple(v//16 for v in origin)
            source.append(tri)
    nodes,triangles=bvh(source,8)
    ref=ref_mesh.read_bytes()
    magic,node_count,tri_count,mtl_count=struct.unpack_from('<4sIII',ref)
    if (magic,node_count,tri_count)!=(b'PBM1',len(nodes),len(triangles)):
        raise ValueError('Capture does not reproduce the supplied geometry')
    start=16+40*node_count
    ids={}
    with tempfile.TemporaryDirectory(prefix='ray-layout-',dir=scene) as tmp:
        tmp=Path(tmp)
        a,b=tmp/'sections.pbs',tmp/'draw-ranks.pbr'
        with a.open('xb') as sections,b.open('xb') as ranks:
            sections.write(struct.pack('<4sI',b'PBS1',tri_count));ranks.write(struct.pack('<4sI',b'PBR1',tri_count))
            for i,tri in enumerate(triangles):
                item=struct.pack('<15fI',*(c for point in tri.positions for c in point),
                    *(c for point in tri.uv for c in point),ids.setdefault(tri.surface,len(ids)))
                if ref[start+64*i:start+64*(i+1)]!=item:
                    raise ValueError(f'Capture differs from geometry at ordered triangle {i}')
                sections.write(struct.pack('<3i',*owner[id(tri)]))
                ranks.write(struct.pack('<I',rank[id(tri)]))
        if len(ids)!=mtl_count:raise ValueError('Capture has distinct material IDs')
        subprocess.run([sys.executable,'-B',str(HERE/'build_coplanar.py'),str(ref_mesh),str(ref_mat),str(tmp/'contacts.pbc')],check=True)
        paths=[ref_mesh,ref_mat,tmp/'sections.pbs',tmp/'draw-ranks.pbr',tmp/'contacts.pbc']
        if args.opacity_level:
            from bake_opacity import bake
            bake(ref_mesh,ref_mat,tmp/'native-opacity.bin',args.opacity_level)
            paths.append(tmp/'native-opacity.bin')
        text='format=1\n'+''.join(f'sha256.{p.name}={hashlib.sha256(p.read_bytes()).hexdigest()}\n' for p in paths)
        for p in paths[2:]:
            with (scene/p.name).open('xb') as out,p.open('rb') as sourceFile:shutil.copyfileobj(sourceFile,out)
        with manifest.open('x',encoding='ascii',newline='\n') as out:out.write(text)
    print('Ready:',tri_count,'native triangles;',len(set(owner.values())),'exact populated sections')

if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('capture',type=Path,help='Root containing the original native capture.json packets')
    p.add_argument('scene',type=Path,help='Existing isolated scene folder containing geometry.pbm and materials.mtl')
    p.add_argument('--opacity-level',type=int,choices=range(1,9),help='Bake four-state opacity micromaps')
    generate(p.parse_args())
