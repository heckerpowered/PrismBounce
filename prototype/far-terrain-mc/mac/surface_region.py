"""Generate a rectangular native surface without allocating its entire 3D voxel field."""
import argparse
from pathlib import Path
import subprocess
import os
import json
import numpy as np
from concurrent.futures import ThreadPoolExecutor

DTYPE=np.dtype([("top_block_y",">i2"),("ground_block_y",">i2"),("leaf_base_y",">i2"),
                ("top_state",">u2"),("ground_state",">u2"),("biomes",">u2"),
                ("top_y",">f4"),("ground_y",">f4"),("grass_tint",">u4"),
                ("foliage_tint",">u4"),("water_tint",">u4")])


def main():
    ap=argparse.ArgumentParser(description=__doc__)
    for n in ['classes','server','lib','client','work','output']:ap.add_argument(n,type=Path)
    ap.add_argument('--java',default='java');ap.add_argument('--seed',type=int,default=123456789)
    ap.add_argument('--rect',type=int,nargs=4,default=(1792,0,1792,1024),metavar=('X','Z','WIDTH','DEPTH'))
    ap.add_argument('--workers',type=int,default=1)
    args=ap.parse_args()
    x0,z0,width,depth=args.rect
    if min(width,depth)<=0 or (x0|z0|width|depth)%16:ap.error('chunk-aligned rect required')
    args.work.mkdir(parents=True,exist_ok=True)
    work=args.work.resolve();bounds=[]
    for oz in range(0,depth,512):
        for ox in range(0,width,512):
            bounds.append((x0+ox,z0+oz,min(512,width-ox),min(512,depth-oz)))
    # Generate the first westward band in the camera's facing direction first.
    bounds.sort(key=lambda b:(abs(b[0]-2304)+abs(b[1]-512),b[1],b[0]))
    classpath=os.pathsep.join(str(p.resolve()) for p in (args.classes,args.server,args.lib/'*'))
    def generate(b):
        x,z,sx,sz=b
        tile=work/f'{args.seed}_{x}_{z}_{sx}_{sz}'
        if not (tile/'surface.bin').is_file():
            tile.mkdir(exist_ok=True)
            # Use a fresh session directory after an interrupted attempt. No existing save is opened or overwritten.
            from tempfile import mkdtemp
            stage=Path(mkdtemp(dir=tile,prefix='work-'))
            cmd=[args.java,'-Xmx3800m','-XX:ActiveProcessorCount=6','--enable-native-access=ALL-UNNAMED','-cp',classpath,
                 'GenerateOracle',str(stage),str(args.client.resolve()),str(args.seed),str(x),str(z),str(sx),str(sz),'--surface']
            (stage/'command.json').write_text(json.dumps(cmd))
            with (stage/'generation.log').open('wb') as log:
                subprocess.run(cmd,check=True,stdout=log,stderr=subprocess.STDOUT,cwd=stage)
            for name in ['surface-states.txt','surface-biomes.txt','surface.bin']:
                (stage/name).replace(tile/name)
        if (tile/'surface.bin').stat().st_size!=sx*sz*DTYPE.itemsize:raise ValueError('Partial tile '+str(tile))
        print('Ready',tile,flush=True)
        return tile,b
    all_states={'minecraft:air':0};all_biomes={}
    fields={name:np.empty((depth,width),dtype=DTYPE[name].newbyteorder('=')) for name in DTYPE.names}
    valid=np.zeros((depth,width),bool)
    with ThreadPoolExecutor(max_workers=args.workers) as executor:
        for tile,(x,z,sx,sz) in executor.map(generate,bounds):
            rows=np.memmap(tile/'surface.bin',mode='r',dtype=DTYPE,shape=(sz//16,sx//16,16,16))
            states=[all_states.setdefault(s,len(all_states)) for s in (tile/'surface-states.txt').read_text().splitlines()]
            biomes=[all_biomes.setdefault(s,len(all_biomes)) for s in (tile/'surface-biomes.txt').read_text().splitlines()]
            if len(all_states)>65536 or len(all_biomes)>65536:raise ValueError('Palette exceeds uint16')
            dest=np.s_[z-z0:z-z0+sz,x-x0:x-x0+sx]
            for key in fields:
                plane=rows[key].transpose(0,2,1,3).reshape(sz,sx)
                if key in ('top_state','ground_state'):plane=np.asarray(states,np.uint16)[plane]
                if key=='biomes':plane=np.asarray(biomes,np.uint16)[plane]
                fields[key][dest]=plane
            valid[dest]=True
    if not valid.all():raise ValueError('incomplete surface')
    args.output.parent.mkdir(parents=True,exist_ok=True)
    np.savez_compressed(args.output,**fields,valid=valid,origin=np.asarray([x0,-64,z0]),
                        seed=np.int64(args.seed),version=np.asarray('26.3'),
                        palette=np.asarray(list(all_states)),biome_palette=np.asarray(list(all_biomes)))
    print(args.output,valid.shape,'full columns',valid.sum(),flush=True)

if __name__=='__main__':
    main()
