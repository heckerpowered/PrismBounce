"""Regenerate the fixed 256-to-1536 block test candidate from an empty output directory."""
from pathlib import Path
import argparse,json,subprocess,sys,time
import numpy as np

here=Path(__file__).resolve().parent
metal=here.parent
generator=metal.parent
sys.path[:0]=[str(generator),str(generator.parent)]
from full_view_archive import export
from assemble_grove import assemble

def build(output):
    flags=['xcrun','clang++','-std=c++20','-O2','-fobjc-arc','-fno-objc-msgsend-selector-stubs','-mmacosx-version-min=15','-I'+str(metal)]
    for name,src in [('biome-probe',here/'biome_probe.mm'),('grove-world',here/'grove_world.mm'),('sparse-metal',metal/'run.mm'),('cold-metal',metal/'cold.mm')]:
        subprocess.run([*flags,src,'-framework','Metal','-framework','Foundation','-framework','OpenGL','-o',output/name],check=True)

def write_domain(output, native):
    positions=np.fromfile(output/'biome-xyz.bin','<i4').reshape(-1,4)
    biomes=np.fromfile(output/'biome-gpu.bin','<i4').reshape(-1,6)
    selected=set(map(tuple,positions[biomes[:,4]==26][:,[0,2]]//16))
    if not selected:raise ValueError('The fixed scene must contain the 26.3 grove biome')
    nodes=sorted({(x+i,z+j) for x,z in selected for i in range(-2,3) for j in range(-2,3)},key=lambda c:(c[1],c[0]))
    chunks=np.array(nodes,dtype='<i4')
    owned=set(map(tuple,np.loadtxt(native,dtype=int)))
    mn=chunks.min(0)
    nx,nz=chunks.max(0)-mn+1
    tiles=np.full((nz,nx),-1,'<i4')
    for i,(x,z) in enumerate(nodes):tiles[z-mn[1],x-mn[0]]=i
    offsets=np.array([(x,z) for z in range(16) for x in range(16)],'<i4')
    (chunks[:,None,:]*16+offsets).tofile(output/'xz.bin')
    chunks.tofile(output/'chunks.bin')
    tiles.tofile(output/'lookup.bin')
    np.array([*mn,nx,nz],'<i4').tofile(output/'domain.bin')
    np.array([c not in owned for c in nodes],dtype='u1').tofile(output/'far.bin')

def run(args):
    out=args.output
    out.mkdir(exist_ok=False,parents=True)
    build(out)
    start=time.perf_counter()
    coords=np.loadtxt(args.camera_chunks,dtype='i4')
    xyz=np.array([[16*x+(7*j+z)%16,48+j*8,16*z+(11*j+x)%16,0] for x,z in coords for j in range(24)],dtype='<i4')
    xyz.tofile(out/'biome-xyz.bin')
    def invoke(name,*arguments):
        with (out/(name+'.log')).open('w') as log:
            subprocess.run([out/name,*arguments],check=True,stdout=log,stderr=subprocess.STDOUT)
    seed=str(args.seed)
    invoke('biome-probe',args.graph,here/'biome_zoom.metal',seed,out/'biome-xyz.bin',out/'biome-gpu.bin')
    write_domain(out,args.native_footprint)
    invoke('sparse-metal',args.graph,seed,out/'xz.bin',out/'ground.bin',here)
    invoke('grove-world',args.graph/'surface.metal',here,out,seed,args.models)
    invoke('cold-metal',args.graph,args.view,metal,seed,out/'base.pbc',here)
    export(out/'base.pbc',out/'base.pxm',args.header)
    quads,ranges=assemble(out)
    stats=np.fromfile(out/'counts.bin','<i4').reshape(-1,4).sum(axis=0)
    report={'seed':args.seed,'radius_blocks':1536,'trees':int(stats[1]),'out_of_span_writes':int(stats[2]),'grove_quads':quads,'draw_ranges':ranges,'seed_to_serialized_scene_s':time.perf_counter()-start}
    (out/'result.json').write_text(json.dumps(report,indent=2))
    print(report)

if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--seed',type=int,default=123456789)
    for field in ('graph','view','camera-chunks','native-footprint','models','header','output'):
        p.add_argument('--'+field,type=Path,required=True)
    run(p.parse_args())
