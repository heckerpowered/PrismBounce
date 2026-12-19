"""Pack optional texture radiance and scene-global light selection for PBM1/MTL1."""
import argparse,csv,hashlib,io,json,math,struct
from pathlib import Path
from zipfile import ZipFile
from PIL import Image

LUMA=(.2126,.7152,.0722)
MAGIC=b'PBE1'
def luminance(c): return sum(a*b for a,b in zip(c,LUMA))
def s2l(x): return x/12.92 if x<=.04045 else ((x+.055)/1.055)**2.4
def f32(x): return struct.unpack('<f',struct.pack('<f',x))[0]
def cross(a,b): return (a[1]*b[2]-a[2]*b[1],a[2]*b[0]-a[0]*b[2],a[0]*b[1]-a[1]*b[0])
def t_area(p):
    e,f=[tuple(b-a for a,b in zip(p[:3],p[k:k+3])) for k in (3,6)]
    return .5*math.hypot(*cross(e,f))

def pbr_masks(path):
    """Read potential emission only. State and radiance belong to this capture."""
    masks = {}
    with ZipFile(path) as archive:
        table = archive.read("materials.tsv").decode("utf-8")
        for row in csv.DictReader(io.StringIO(table), delimiter="\t"):
            if not row["emission"]:
                continue
            sprite = row["sprite"]
            w, h = int(row["frameWidth"]), int(row["frameHeight"])
            with archive.open("surface/" + sprite.removeprefix("minecraft:") + ".png") as file:
                with Image.open(file) as image:
                    if w <= 0 or h <= 0 or image.mode != "RGB" or image.width % w or image.height % h:
                        raise ValueError(f"Invalid PBR emission mask for {sprite}")
                    alpha = image.crop((0, 0, w, h)).getchannel("B").tobytes()
            masks[sprite] = (row["frameSha256"], alpha)
    return masks


def texture(m, native_rgba, w, h, state, policy, authored, fallback_strength, pbr=None):
    """Authored inputs override all fallback including explicit zero radiance.
    Vanilla fallback whitelist is an approximation, not a canonical emissive mask.
    Native atlas alpha gates all emitting texels for cutout surfaces.
    """
    key=m['sprite']
    if authored is not None:
        if not authored.get('enabled',True):
            return ()
        q=Path(authored['path'])
        with Image.open(q) as image:
            if image.format!='PNG' or image.size!=(w,h):
                raise ValueError(f'{key}: use a {w}×{h} RGBA PNG matching sprite frame')
            rgba=image.convert('RGBA')
            pixels=struct.iter_unpack('4B',rgba.tobytes())
        scale=float(authored.get('strength',1.))
        if scale<0 or not math.isfinite(scale):raise ValueError('invalid authored strength')
    elif state:
        scale=fallback_strength*state/15.
        pixels=[]
        mask = None
        if pbr is not None:
            expected, values = pbr
            # Match the anonymous MTL1 lookup even when an atlas discards
            # unpainted RGB beneath transparent texels.
            encoded = bytearray(native_rgba)
            for i in range(0, len(encoded), 4):
                if encoded[i+3] == 0:
                    encoded[i:i+4] = b'\0\0\0\0'
            if hashlib.sha256(struct.pack("<II", w, h) + encoded).hexdigest() == expected:
                mask = values
        for i,(r,g,b,a) in enumerate(struct.iter_unpack('4B',native_rgba)):
            # Heuristic fallback for captured vanilla lantern flame/window and torch flame.
            # Body pixels have lower R than flame in these particular vanilla sprites.
            if mask is not None:
                alpha=mask[i]
            elif key in ('minecraft:block/lantern','minecraft:block/torch','minecraft:block/wall_torch'):
                alpha=255 if r>=185 and r>g*.91 and g>b*1.06 else 0
            elif key in ('minecraft:block/soul_lantern','minecraft:block/soul_torch','minecraft:block/soul_wall_torch'):
                alpha=255 if b>=155 and g>r*1.3 else 0
            else:
                alpha=0 # No implicit whole-texture emitters.
            pixels.append((r,g,b,alpha))
    else:
        return ()
    out=[]
    for i,(r,g,b,a) in enumerate(pixels):
        covered=(native_rgba[i*4+3]/255.)
        coverage=1. if policy==0 else (float(covered>=.5) if policy==1 else covered)
        coeff=scale*a/255.*coverage
        out.append(tuple(s2l(v/255.)*coeff for v in (r,g,b)))
    return tuple(out)

def pack(mesh,mtl,metadata,authored,fallback_strength=12.,*,masks=None):
    if not math.isfinite(fallback_strength) or fallback_strength<0:raise ValueError('invalid fallback strength')
    mm,n,t,mat=struct.unpack_from('<4sIII',mesh); ms,c,first,texels=struct.unpack_from('<4sIII',mtl)
    if mm!=b'PBM1' or ms!=b'MTL1' or mat!=c or c!=len(metadata) or len(mesh)!=16+n*40+t*64 or len(mtl)!=(first+texels)*4 or first!=4+8*c:
        raise ValueError('unexpected PBM1/MTL1 layout')
    descriptors=[]; colors=[]; weights=[]
    for i,m in enumerate(metadata):
        w,h,base,alpha,tint,state,baked,_=struct.unpack_from('<8I',mtl,16+32*i)
        if not w or not h or base+w*h>texels or state>15 or alpha>2:raise ValueError('invalid material')
        rgba=mtl[(first+base)*4:(first+base+w*h)*4]
        mask = masks.get(m['sprite']) if masks else None
        values=texture(m,rgba,w,h,state,alpha,authored.get((m['atlas'],m['sprite'])),fallback_strength,mask)
        avg=sum(map(luminance,values))/(w*h)
        descriptors.append((w,h,len(colors),int(avg>0.)))
        if avg>0.: colors.extend(values)
        weights.append(avg)
    candidate=[]
    for j in range(t):
        *p,mid=struct.unpack_from('<15fI',mesh,16+n*40+64*j)
        area=t_area(p)
        if area>0 and weights[mid]>0.:candidate.append((j,area,area*weights[mid]))
    total=math.fsum(row[2] for row in candidate)
    cumulative=0.; last=0.; emitters=[]; inverse_area_pdf=[0.]*t
    for idx,(j,area,weight) in enumerate(candidate):
        cumulative+=weight
        cdf=1. if idx==len(candidate)-1 else min(1.,f32(cumulative/total))
        if cdf<=last:continue
        area_pdf=f32((cdf-last)/area)
        emitters.append((j,cdf,area_pdf,0))
        inverse_area_pdf[j]=area_pdf
        last=cdf
    first_colors=8+4*c+4*len(emitters)+t
    # material (4 words), emitter records (4 words), triangle PDF reverse map, RGBA32F.
    return (struct.pack('<4s7I',MAGIC,c,t,len(emitters),first_colors,len(colors),0,0)+
          b''.join(struct.pack('<4I',*d) for d in descriptors)+
          b''.join(struct.pack('<IffI',*e) for e in emitters)+
          struct.pack('<%df'%t,*inverse_area_pdf)+
          b''.join(struct.pack('<4f',*rgb,0.) for rgb in colors))

def run():
    p=argparse.ArgumentParser(description=__doc__)
    for name in ('mesh','materials','metadata','output','overrides'):
        p.add_argument('--'+name,type=Path,required=name!='overrides')
    p.add_argument('--fallback-strength',type=float,default=12.)
    p.add_argument('--pbr',type=Path,help='Use matching PrismBounce PBR masks for state-lit sprites')
    a=p.parse_args()
    lut={}
    if a.overrides:
        for r in json.loads(a.overrides.read_text(encoding='utf-8')):
            q=(a.overrides.parent/r['path']).resolve()
            if not q.is_relative_to(a.overrides.parent.resolve()):raise ValueError('override path escaped')
            lut[(r['atlas'],r['sprite'])]={**r,'path':str(q)}
    masks=pbr_masks(a.pbr) if a.pbr else None
    b=pack(a.mesh.read_bytes(),a.materials.read_bytes(),json.loads(a.metadata.read_text(encoding='utf-8')),
           lut,a.fallback_strength,masks=masks)
    with a.output.open('xb') as f:f.write(b)
    print('materials,triangles,emitters,firstColorWord,emittingTexels:',struct.unpack_from('<5I',b,4), 'bytes', len(b))
if __name__=='__main__':run()
