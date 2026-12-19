"""Locked-view inputs. Only the selected inner mesh and its opaque horizon depths are reused."""
import json,os,sys,zlib
from pathlib import Path
import numpy as np

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from adaptive_surface import COLUMN, surface_attributes
from bake_outer import VERTEX, VIEW_BYTES, SPRITES, biome_surfaces, mesh_tile
import archive_io as mesh

D=Path(os.environ.get('PRISM_PROXY_OUT','output')).resolve()
input_dir=Path(os.environ.get('PRISM_PROXY_INPUT',Path(__file__).resolve().parents[1]/'inputs')).resolve()
CAM=json.loads((input_dir/'camera.json').read_text())
EYE=np.array(CAM['eye'])
A=np.deg2rad(-CAM['yaw'])+np.linspace(-.82,.82,1537)
R=np.geomspace(1_024_000,2_000_000,385)
knots=[6400,12800,25600,51200,64000]
MODES={'extend':R,'rebuild':np.concatenate([np.geomspace(16*a,16*b,n+1)[:-1] for a,b,n in zip(knots,knots[1:],(448,384,320,128))]+[R])}

def runtime():
    java=Path(os.environ['JAVA_HOME'])/'bin/java'
    return java,os.environ['PRISM_GENERATION_CP'],os.environ['PRISM_CLIENT_ASSETS']

def world_xz(r,c,radii=R):
    return np.stack((EYE[0]+radii[r]*np.sin(A[c]),EYE[2]+radii[r]*np.cos(A[c])),axis=-1)

def depth(mode):
    with np.load(input_dir/(mode+'-depth.npz'),allow_pickle=False) as file:
        strip=file['strip']
    if strip.shape!=(17,43,960) or strip.dtype!=np.float32:raise ValueError('Invalid depth input')
    frames=np.zeros((17,540,960),'f4')
    frames[:,174:217]=strip
    return frames

def query_indices(cells):
    vertex=cells+cells//(len(A)-1)
    return np.unique(np.concatenate([vertex,vertex+1,vertex+len(A),vertex+len(A)+1]))

def scene(name,base,rows):
    head,_,inner=mesh.read(base)
    wrapper=zlib.decompress(base.read_bytes())[:VIEW_BYTES]
    if wrapper[:4]!=b'PXV1':raise ValueError('Locked view required')
    mesh.write(head,125000,inner+list(rows),D/(name+'.pxv'),wrapper)

def attributes(columns):
    names=(input_dir/'biomes.txt').read_text().splitlines()
    return surface_attributes(columns['top'],columns['biome'],columns['tint'],columns['wet']!=0,*biome_surfaces(names))
def build_rows(cells,query,columns,radii=R):
    # Every tile retains the original reference origin, indices, winding and atlas coordinates.
    from bake_outer import packed_origin
    row,col=np.divmod(cells,len(A)-1)
    tile=(row//32)*((len(A)-1)//32)+col//32
    order=np.argsort(tile,kind='stable'); tile=tile[order]
    heights,mat,rgb=attributes(columns)
    rects=json.loads((input_dir/'atlas.json').read_text())['atlas']
    atlas=np.array([rects[k] for k in SPRITES])
    out=[]
    for subset in np.split(order,np.flatnonzero(np.diff(tile))+1) if cells.size else []:
        r,c=row[subset],col[subset]
        tr,tc=r[0]//32*32,c[0]//32*32
        ox,oz=np.floor(world_xz(tr+16,tc+16,radii)/16).astype('i8')*16
        positions=np.empty((33,33,3))
        material=np.zeros((33,33),np.uint8)
        colours=np.zeros((33,33),'u4')
        ri,ci=r-tr,c-tc
        for di,dj in ((0,0),(1,0),(0,1),(1,1)):
            ids=(r+di)*len(A)+c+dj
            take=np.searchsorted(query,ids)
            assert np.array_equal(query[take],ids)
            positions[ri+di,ci+dj,::2]=world_xz(r+di,c+dj,radii)
            positions[ri+di,ci+dj,1]=heights[take]
            if di==0 and dj==0:
                material[ri,ci]=mat[take]
                colours[ri,ci]=rgb[take]
        out.append(mesh_tile(positions,material,colours,atlas,ri,ci,(int(ox),64,int(oz))))
    return out
