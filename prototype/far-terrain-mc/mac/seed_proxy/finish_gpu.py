"""Package the Metal quads in the locked-view Minecraft section format."""
import argparse,json
from pathlib import Path
from tempfile import TemporaryDirectory
from time import perf_counter
import numpy as np
from inputs import D,EYE,VERTEX,depth,mesh,input_dir,scene
from generator import raster
from bake_outer import packed_origin
from batch_outer_layers import Part
from batch_fixed_view import batch_fixed_view
from clip_surface import cut_field

RECORD=np.dtype([('id','<u4'),('x','<i4'),('z','<i4'),('vertices',VERTEX,4)])
def read_quads(path):
    quads=np.fromfile(path,RECORD)
    if quads.size==0:return []
    cell=quads['id']
    tr,tc=cell//(1536*32),cell%1536//32
    tile=tr*48+tc
    order=np.lexsort((cell,tile));result=[]
    for group in np.split(order,np.flatnonzero(np.diff(tile[order]))+1):
        q=quads[group];x,z=int(q['x'][0]),int(q['z'][0])
        if np.any(q['x']!=x) or np.any(q['z']!=z):raise ValueError('Inconsistent tile origin')
        # Increasing azimuth followed by increasing radius winds downward.
        ix=(4*np.arange(len(q))[:,None]+[0,3,2,2,1,0]).astype('<u2')
        result.append((packed_origin(x,64,z),0,ix.size,2,q['vertices'].tobytes(),ix.tobytes()))
    return result

def main():
    p=argparse.ArgumentParser();p.add_argument('mode',choices=['rebuild','extend']);p.add_argument('quads',type=Path);p.add_argument('name');a=p.parse_args()
    D.mkdir(exist_ok=True,parents=True);start=perf_counter()
    rows=read_quads(a.quads);original=sum(r[2]//3 for r in rows)
    if a.mode=='rebuild':rows=list(cut_field(rows,np.asarray(json.loads((input_dir/'boxes.json').read_text()))))
    clipped=sum(r[2]//3 for r in rows)
    with TemporaryDirectory(dir=D) as tmp:
        selected=raster(rows,depth(a.mode),Path(tmp))
    field=sum(r[2]//3 for r in selected)
    if a.mode=='rebuild':selected.extend(mesh.read(input_dir/'native-patches.pxm')[2])
    base=input_dir/(a.mode+'-base.pxv')
    header,_,inner=mesh.read(base)
    anchor=(int(EYE[0])//16*16-(102400 if a.mode=='rebuild' else 1024000),64,int(EYE[2])//16*16)
    parts=[Part(*r) for r in selected];used={r[0] for r in inner}
    groups=batch_fixed_view(parts,EYE,anchor,used) if parts else []
    if groups is None:groups=selected
    mesh.write(header,125000,groups,D/(a.name+'-delta.pxm'))
    pack=perf_counter();scene(a.name,base,groups)
    report=dict(before_clip=original,after_clip=clipped,field_winners=field,total_triangles=sum(r[2]//3 for r in groups),draws=len(groups),clip_select_batch_delta_s=pack-start,snapshot_write_s=perf_counter()-pack)
    print(report);(D/(a.name+'-finish.json')).write_text(json.dumps(report,indent=2))
if __name__=='__main__':main()
