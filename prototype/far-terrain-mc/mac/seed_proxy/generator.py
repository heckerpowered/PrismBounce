"""Generate world-space proxy triangles from bounded seed queries and locked-camera depth."""
import argparse,json,os,struct,subprocess,sys
from pathlib import Path
from time import perf_counter
from tempfile import TemporaryDirectory
import numpy as np
from inputs import D, A, EYE, CAM, COLUMN, VERTEX, mesh, runtime, world_xz, build_rows, attributes, input_dir, MODES, depth, query_indices, scene
from planner import rays_for_grid, select_cells
from clip_surface import cut_field
from batch_outer_layers import Part
from batch_fixed_view import batch_fixed_view

class SeedService:
    def __init__(self,work):
        self.work=work
        java,cp,assets=runtime()
        self.proc=subprocess.Popen([java,'-Xmx1800m','-XX:ActiveProcessorCount=7','-cp',os.pathsep.join((str(Path(__file__).resolve().parent),cp)),'BoundedSurvey',assets,str(CAM['seed'])],cwd=D,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,bufsize=1)
        self.wait('SURVEY_READY')
    def wait(self,marker):
        tail=[]
        for line in self.proc.stdout:
            if marker in line:return
            tail=(tail+[line.strip()])[-12:]
        raise RuntimeError('Seed worker stopped: '+' '.join(tail))
    def query(self,command,request,dtype):
        if not len(request):return np.empty(0,dtype)
        source=self.work/'query.bin';target=self.work/'output.bin'
        request.astype('>i4').tofile(source)
        self.proc.stdin.write(f'{command}\t{source}\t{target}\n')
        self.proc.stdin.flush()
        self.wait('SURVEY_DONE '+str(len(request)))
        result=np.fromfile(target,dtype)
        if len(result)!=len(request):raise ValueError('Incomplete seed response')
        return result
    def close(self):
        self.proc.stdin.close()
        if self.proc.wait()!=0:raise RuntimeError('World generator did not close cleanly')

def quad_bounds(radii,query,lower,upper):
    shape=(len(radii),len(A))
    lo=np.full(shape,-65.,'f4');hi=np.full(shape,333.,'f4')
    lo.ravel()[query]=lower;hi.ravel()[query]=upper
    def four(v):return (v[:-1,:-1],v[1:,:-1],v[:-1,1:],v[1:,1:])
    return np.minimum.reduce(four(lo)),np.maximum.reduce(four(hi))

def geometry(mode,worker,times,frames,use_native=True):
    start=perf_counter()
    radii=MODES[mode]
    rays=rays_for_grid(CAM,A,radii,frames)
    floors=np.full((len(radii)-1,len(A)-1),512.,'f4')
    cells=select_cells(radii,A,rays,EYE[1],floors=floors)
    q=query_indices(cells)
    # Any one corner can lift the entire triangle. Give each shared vertex the lowest
    # cutoff requested by any adjacent cell, including the maximum 12-block canopy.
    low=np.full((len(radii),len(A)),320.,'f4')
    for di,dj in ((0,0),(1,0),(0,1),(1,1)):
        sub=low[di:di+len(radii)-1,dj:dj+len(A)-1]
        np.minimum(sub,floors,out=sub)
    ycut=np.clip(np.floor((low.ravel()[q]-14)/16)*16,-64,304).astype('i4')
    def coords(q):return np.floor(world_xz(*np.divmod(q,len(A)),radii)).astype('i4')
    points=coords(q)
    t=perf_counter()
    tops=worker.query('H',np.column_stack((points,ycut)),'>i2').astype('i4')
    # A clipped result is an upper bound. Its exact material and top are only needed
    # if the four-corner interval survives the screen/depth test.
    lower=np.where(tops<ycut,-65,tops+1)
    bounds=quad_bounds(radii,q,lower,tops+13)
    potential=np.intersect1d(cells,select_cells(radii,A,rays,EYE[1],bounds),assume_unique=True)
    q2=query_indices(potential)
    t2=perf_counter()
    previous=np.searchsorted(q,q2)
    cached_top=tops[previous]
    known=cached_top>=ycut[previous]
    request=np.column_stack((coords(q2),np.where(known,cached_top,-2147483648)))
    details=worker.query('M',request,COLUMN)
    times['reused_heights']=int(known.sum())
    heights=attributes(details)[0]
    bounds=quad_bounds(radii,q2,heights,heights)
    visible=np.intersect1d(potential,select_cells(radii,A,rays,EYE[1],bounds),assume_unique=True)
    rows=build_rows(visible,q2,details,radii)
    if mode=='rebuild' and use_native:
        rows=list(cut_field(rows,np.asarray(json.loads((input_dir/'boxes.json').read_text()))))
    times.update(footprint_s=t-start,bounded_heights_s=t2-t,materials_and_mesh_s=perf_counter()-t2,initial_cells=len(cells),bound_columns=len(q),exact_columns=len(q2),surface_cells=len(visible),candidate_triangles=sum(r[2]//3 for r in rows),depth_surviving_rays=rays.count)
    return rows

def raster(rows,frames,work):
    # Match terrain.vsh's two float32 additions before multiplying the matrices.
    def distance(row):
        v=np.asarray(mesh.origin(row[0]))+8-EYE
        return v@v
    ordered=sorted(rows,key=distance)
    cam_block=np.floor(EYE).astype('i4')
    count=sum(n//3 for _,_,n,*_ in ordered)
    strip_y0,strip_y1=174,217
    # At this locked camera the entire legal-height interval projects into these rows.
    camrot=np.array(CAM['rotation']).reshape(4,4).T[:3,:3]
    for radius in [102400,2.e6]:
        for y in [-65,333]:
            rel=np.column_stack((radius*np.sin(A),np.full(len(A),y-EYE[1]),radius*np.cos(A)))@camrot.T
            sy=270*(1-CAM['projection'][5]*rel[:,1]/-rel[:,2])
            if sy.min()<strip_y0+1 or sy.max()>=strip_y1-1:raise ValueError('Capture strip misses terrain')
    with (work/'raster-depth.bin').open('wb') as f:
        f.write(struct.pack('<II',540-strip_y1,strip_y1-strip_y0))
        for frame in frames:f.write(frame[strip_y0:strip_y1][::-1].astype('<f4').tobytes())
    with (work/'raster-vertices.bin').open('wb') as f:
        f.write(struct.pack('<I',count))
        for field in ('rotation','projection'):f.write(np.asarray(CAM[field],'<f4').tobytes())
        for k,_,_,w,v,ix in ordered:
            xyz=np.frombuffer(v,VERTEX)['pos']
            pos=(xyz+(np.asarray(mesh.origin(k))-cam_block).astype('f4'))+(cam_block-EYE).astype('f4')
            f.write(pos[np.frombuffer(ix,'<u'+str(w))].tobytes())
    subprocess.run([Path(__file__).with_name('raster'),work/'raster-vertices.bin',work/'raster-depth.bin',work/'keep.bin'],check=True)
    result=[];first=0
    keep=np.fromfile(work/'keep.bin','u1')!=0
    assert len(keep)==count
    for k,l,n,w,v,ix in ordered:
        mask=keep[first:first+n//3];first+=n//3
        if not mask.any():continue
        tri=np.frombuffer(ix,'<u'+str(w)).reshape(-1,3)[mask]
        used,inv=np.unique(tri,return_inverse=True)
        result.append((k,l,inv.size,2,np.frombuffer(v,VERTEX)[used].tobytes(),inv.astype('<u2').tobytes()))
    return result

def generate(mode,worker,work,record,use_native=True):
    start=perf_counter()
    frames=depth(mode)
    rows=geometry(mode,worker,record,frames,use_native)
    before=perf_counter()
    selected=raster(rows,frames,work)
    record.update(id_selection_s=perf_counter()-before,field_winners=sum(r[2]//3 for r in selected))
    base=input_dir/(mode+'-base.pxv')
    if mode=='rebuild' and use_native:
        selected.extend(mesh.read(input_dir/'native-patches.pxm')[2])
    pre_batch=perf_counter()
    header,_,inner=mesh.read(base)
    keys={r[0] for r in inner}
    anchor_x=6400*16 if mode=='rebuild' else 1024000
    anchor=(int(EYE[0])//16*16-anchor_x,64,int(EYE[2])//16*16)
    parts=[Part(*r) for r in selected]
    grouped=batch_fixed_view(parts,EYE,anchor,keys) if parts else []
    if grouped is None:grouped=selected
    record['triangles']=sum(r[2]//3 for r in grouped)
    record['ranges']=len(grouped)
    name=mode if use_native else 'seed-only'
    mesh.write(header,125000,grouped,D/(name+'-delta.pxm'))
    record.update(batch_and_delta_write_s=perf_counter()-pre_batch,generation_s=perf_counter()-start)
    pack=perf_counter()
    scene(name,base,grouped)
    record['full_archive_write_s']=perf_counter()-pack

def main():
    p=argparse.ArgumentParser()
    p.add_argument('mode',choices=MODES)
    p.add_argument('--runs',type=int,default=1)
    p.add_argument('--seed-only',action='store_true')
    a=p.parse_args();out=[]
    D.mkdir(parents=True,exist_ok=True)
    if a.seed_only and a.mode!='rebuild':p.error('--seed-only requires rebuild')
    if a.runs<1:p.error('--runs must be positive')
    with TemporaryDirectory(dir=D) as folder:
        work=Path(folder)
        t=perf_counter();worker=SeedService(work);startup=perf_counter()-t
        try:
            for i in range(a.runs):
                record={'run':i+1};generate(a.mode,worker,work,record,not a.seed_only);out.append(record);print(record,flush=True)
        finally:worker.close()
    name='seed-only' if a.seed_only else a.mode
    (D/(name+'-generation.json')).write_text(json.dumps(dict(worker_startup_s=startup,runs=out),indent=2))
if __name__=='__main__':main()
