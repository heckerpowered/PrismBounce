"""Render just the Fabric far-terrain stages offscreen on Metal, using a PFT and a PFS."""
import argparse
import json
import math
import re
import shutil
import struct
import subprocess
from pathlib import Path

import numpy as np
from PIL import Image

here = Path(__file__).resolve().parent
parser = argparse.ArgumentParser(description=__doc__)
for name in ("pft", "surface", "camera", "out", "runner"):
    parser.add_argument("--" + name, required=True, type=Path)
parser.add_argument("--shaders", type=Path, default=here.parent / "src/main/resources/assets/prism_ultrafar/shaders")
parser.add_argument("--landscape", type=Path, help="optional PFL1 ground and canopy file")
parser.add_argument("--distant-landscape", type=Path, help="optional complete PFL1 with one sample per coarse PFT cell")
parser.add_argument("--samples", type=int, choices=range(1,5), default=1)
parser.add_argument("--old-mid", type=Path, help="8-block PFT for the legacy two-field shader comparison")
parser.add_argument("--old-near", type=float, default=0)
parser.add_argument("--empty-coarse", action="store_true")
parser.add_argument("--owned-radius", type=int, default=0, help="mark fully drawn section columns in a centered square (blocks)")
parser.add_argument("--probe", action="store_true", help="write distance, state id, normal code, source id as RGBA float")
args = parser.parse_args()
out = args.out.resolve()
out.mkdir(parents=True, exist_ok=True)
cam = json.loads(args.camera.read_text())
def append_terrain(stream, path, empty=False, preserve_grid=False):
    terrain = path.read_bytes()
    magic, seed, x, z, pitch, count, floor, height = struct.unpack_from("<4sqiiiiii", terrain)
    if magic != b"PFT1" or floor != -64 or height != 384 or len(terrain) != 36+48*count**2:
        raise ValueError("Invalid PFT1 terrain file")
    if empty:
        if not preserve_grid:
            pitch, count = pitch*count, 1
        payload = np.zeros((count, count, 48), dtype=np.uint8)
    else:
        payload = np.frombuffer(terrain, np.uint8, offset=36).reshape(count,count,48)
    first = np.array([(n&-n).bit_length()-1 if n else 384 for n in range(256)])
    last = np.array([n.bit_length() for n in range(256)])
    low = np.full((count,count),384)
    high = np.zeros_like(low)
    for band in range(48):
        b = payload[:,:,band]
        low = np.minimum(low,np.where(b==0,384,band*8+first[b]))
        high = np.maximum(high,np.where(b==0,0,band*8+last[b]))
    ranges=[]
    while True:
        ranges.append(np.where(high,low|(high<<16),0).astype("<u4"))
        n=len(low)
        if n==1:break
        low=low.reshape(n//2,2,n//2,2).min(axis=(1,3))
        high=high.reshape(n//2,2,n//2,2).max(axis=(1,3))
    base=stream.tell()//4
    for level in reversed(ranges):stream.write(level.tobytes())
    mask=stream.tell()//4
    stream.write(payload.tobytes())
    return seed, x, z, pitch, count, base, mask

with (out/"terrain.u32").open("wb") as stream:
    seed,x,z,pitch,count,base,mask=append_terrain(stream,args.pft,args.empty_coarse,args.distant_landscape is not None)
    if args.old_mid:
        old_seed,mx,mz,mp,mn,mbase,mmask=append_terrain(stream,args.old_mid)
        if old_seed!=seed:raise ValueError("Legacy input seeds differ")
pfs=np.memmap(args.surface,mode="r",dtype="<u4")
sx,sy,sz=pfs[4:7].view("<i4").tolist();nx,ny,nz=map(int,pfs[7:10])
cols=int(pfs[12])+nx*nz+1
column_ranges=pfs[cols:cols+nx*nz].reshape(nz,nx)
all_valid=np.all((column_ranges>>31)!=0)
if int(pfs[1])!=pfs.size:raise ValueError('PFS1 length mismatch')
padded=np.pad(column_ranges,((0,(-nz)%8),(0,(-nx)%8)))
groups=padded.reshape(padded.shape[0]//8,8,padded.shape[1]//8,8)
tops=(groups>>16)&32767
maximum=tops.max(axis=(1,3))
minimum=np.where(tops>0,groups&65535,65535).min(axis=(1,3))
group_bounds=np.where(maximum>0,(maximum<<16)|minimum,0).astype('<u4')
surface_upload=out/'surface.u32'
with surface_upload.open('wb') as f:
    pfs.tofile(f)
    group_bounds.tofile(f)
assert seed==struct.unpack("<q",pfs[2:4].tobytes())[0]
eye=np.array(cam["eye"]);width,height=cam["width"],cam["height"]
factor=math.tan(math.radians(cam["verticalFov"])/2)
inv=np.eye(4,dtype="<f4")
inv[:3,0]=np.array(cam["right"])*factor*width/height
inv[:3,1]=np.array(cam["up"])*factor
inv[:3,2]=0
inv[:3,3]=cam["forward"]
corners=np.array([[px,py,pz] for px in (x,x+pitch*count) for py in (-64,320) for pz in (z,z+pitch*count)])-eye
depth=corners@cam["forward"]
rect=(-1.,-1.,1.,1.)
if np.all(depth<=.01):
    rect=(0.,0.,0.,0.)
elif np.all(depth>.01):
    screen_x=corners@cam["right"]/(depth*factor*width/height)
    screen_y=corners@cam["up"]/(depth*factor)
    rect=(max(-1.,screen_x.min()-2/width),max(-1.,screen_y.min()-2/height),
          min(1.,screen_x.max()+2/width),min(1.,screen_y.max()+2/height))
    if rect[0]>=rect[2] or rect[1]>=rect[3]:rect=(0.,0.,0.,0.)
params=inv.T.tobytes()+struct.pack("<8f4i4f4f4i",eye[0]-x,eye[1],eye[2]-z,pitch,*rect,
    count,mask,1,args.samples,0,1,0,args.old_near,
    sx-x,sy,sz-z,1,nx,ny,nz,int(all_valid))
if args.old_mid:
    params=params[:128]+struct.pack("<4f4i",mx-x,mz-z,mp,1.,mn,mmask,mbase,0)
def landscape_grid(path):
    size = path.stat().st_size
    if size < 80 or size % 4 or size > 0x7fffffff:
        raise ValueError(f"Invalid PFL1 file size: {path}")
    with path.open("rb") as stream:
        magic, words, land_seed, lx, lz, lw, ld, lp, nx, nz, cells, states, nstates, sprites, nsprites, colors, ncolors, mips, levels = struct.unpack("<4sIq16i", stream.read(80))
    if magic != b"PFL1" or words*4 != size or land_seed != seed or lp <= 0 or lp & (lp-1) or nx < 1 or nz < 1 or (lw, ld) != (nx*lp, nz*lp):
        raise ValueError(f"PFL1 extent, seed or file size does not match: {path}")
    if (not 1 <= nstates <= 65536 or not 1 <= nsprites <= 0xffffff or not 1 <= ncolors <= 65535 or states != 20
            or sprites != states+14*nstates or colors != sprites+341*nsprites or cells != colors+3*ncolors
            or mips != cells+4*nx*nz or not 1 <= levels <= 31 or mips+3*levels > words):
        raise ValueError(f"Invalid PFL1 table layout: {path}")
    table = np.memmap(path, mode="r", dtype="<u4")
    mip_x, mip_z = nx, nz
    at = mips + 3*levels + ((nx+15)//16)*((nz+15)//16)
    for level in range(levels):
        first = mips + level*3
        if tuple(table[first:first+3]) != (at, mip_x, mip_z) or (mip_x == mip_z == 1) != (level == levels-1):
            raise ValueError(f"Invalid PFL1 mip directory: {path}")
        at += 4*mip_x*mip_z
        mip_x, mip_z = (mip_x+1)//2, (mip_z+1)//2
    if at != words:
        raise ValueError(f"Invalid PFL1 mip size: {path}")
    faces = table[states:sprites].reshape(nstates,14)[:,2:]
    if np.any((faces & 0xffffff) >= nsprites) or np.any((faces >> 24) > 6):
        raise ValueError(f"Invalid PFL1 sprite reference: {path}")
    complete = True
    records = table[cells:mips].reshape(-1,4)
    for start in range(0, len(records), 65536):
        batch = records[start:start+65536]
        if (np.any((batch[:,1] & 65535) >= nstates) or np.any((batch[:,1] >> 16) >= nstates)
                or np.any((batch[:,2] & 65535) >= ncolors) or np.any((batch[:,2] >> 16) >= ncolors)):
            raise ValueError(f"Invalid PFL1 cell palette reference: {path}")
        complete = complete and bool(np.all(batch[:,3] >> 31))
    return lx, lz, lp, nx, nz, complete, words

empty_header = struct.pack("<4sI24xI44x", b"PFL1", 20, 1)
mid = args.landscape
mid_params = (0., 0., 1., 0., 0, 0, 0)
mid_words = len(empty_header)//4
if mid is not None:
    lx, lz, lp, lnx, lnz, complete, mid_words = landscape_grid(mid)
    if lx < x or lz < z or lx + lnx*lp > x + count*pitch or lz + lnz*lp > z + count*pitch:
        raise ValueError("Landscape data exceeds the coarse terrain extent")
    mid_params = (lx-x, lz-z, lp, 1., lnx, lnz, int(complete))

distant = args.distant_landscape
if distant is not None:
    lx, lz, lp, lnx, lnz, complete, distant_words = landscape_grid(distant)
    if not complete or (lx, lz, lp, lnx, lnz) != (x, z, pitch, count, count):
        raise ValueError("Distant landscape must match the coarse origin, pitch and grid size and cover every cell")
    if (mid_words + distant_words)*4 > 0x7fffffff:
        raise ValueError("Combined landscape data exceeds the upload buffer size limit")
    landscape = out / "landscape.u32"
    if landscape.resolve() in (distant.resolve(), mid.resolve() if mid else None):
        raise ValueError("The combined landscape output would overwrite a PFL1 input")
    with landscape.open("wb") as dst:
        if mid is None:
            dst.write(empty_header)
        else:
            from stitch_landscape import read, stitched_words
            stitched_words(read(mid),read(distant)).tofile(dst)
        with distant.open("rb") as src:
            shutil.copyfileobj(src, dst)
elif mid is not None:
    landscape = mid
else:
    landscape = out / "empty.pfl"
    landscape.write_bytes(empty_header)
land_params = (*mid_params, mid_words if distant is not None else 0)
(out/"camera.bin").write_bytes(params + struct.pack("<4f4i", *land_params))
origin=np.floor((eye[[0,2]]-args.owned_radius)/16).astype(int)*16
end=np.ceil((eye[[0,2]]+args.owned_radius)/16).astype(int)*16
w,d=(end-origin)//16 if args.owned_radius else (0,0)
(out/"ownership.u32").write_bytes(struct.pack("<4i",origin[0]-x,origin[1]-z,w,d)+np.full(w*d,0xffffff,dtype="<u4").tobytes())
def expand(file):
    s=file.read_text()
    return re.sub(r'#include <prism_ultrafar:([^>]+)>',lambda m:expand(args.shaders/"include"/m[1]),s)
for stage,ext in [('vert','vsh'),('frag','fsh')]:
    s=expand(args.shaders/"core"/("terrain."+ext))
    s=s.replace("#version 330","#version 330\n#extension GL_ARB_shading_language_420pack : require")
    for name,binding in [('FarCamera',0),('Fog',4)]:
        s=re.sub(r'layout\(std140\) uniform '+name+r'\b',f'layout(std140,binding={binding}) uniform '+name,s)
    for name,binding in [('FarTerrain',1),('FarSurface',2),('FarOwnership',3),('FarLandscape',5)]:
        s=s.replace('uniform usamplerBuffer '+name+';',f'layout(binding={binding}) uniform usamplerBuffer '+name+';')
    if args.probe and stage=="frag":
        s=s[:s.rindex("void main()")]+"""void main(){
            vec3 d=rayAt(ndc);
            float cone=max(length(rayAt(ndc+dFdx(ndc))-d),length(rayAt(ndc+dFdy(ndc))-d));
            SceneHit h;
            if(!sceneTrace(eyePitch.xyz,d,0.,1.e8,cone,true,h))discard;
            fragColor=vec4(h.t,float(h.state),dot(h.normal,vec3(1.,3.,9.)),h.authoritative?1.:2.);
        }"""
    source=out/("far."+stage); source.write_text(s)
    spv=out/(stage+".spv")
    subprocess.run(["glslc",str(source),"-o",str(spv)],check=True)
    subprocess.run(["spirv-cross",str(spv),"--msl","--msl-version","20100","--msl-texture-buffer-native",
                    "--msl-decoration-binding","--output",str(out/(stage+".metal"))],check=True)
command=[args.runner.resolve(),str(width),str(height),out/'vert.metal',out/'frag.metal',out/'camera.bin',
         out/'terrain.u32',surface_upload.resolve(),out/'ownership.u32',landscape.resolve(),out/'pixels.rgba32f']
result=subprocess.run(command,check=True,stdout=subprocess.PIPE,text=True)
(out/'gpu.txt').write_text(result.stdout)
print(result.stdout.strip())
if not args.probe:
    c=np.fromfile(out/'pixels.rgba32f','<f4').reshape(height,width,4)
    a=c[:,:,3:4]
    sky=np.array([.53,.68,.89])
    rgb=c[:,:,:3]*a+sky*(1-a)
    Image.fromarray(np.uint8(np.clip(rgb*255+.5,0,255))).save(out/'render.png')
