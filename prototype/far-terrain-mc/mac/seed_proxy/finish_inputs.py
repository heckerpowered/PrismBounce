"""Upload immutable draw state and existing patch buffers for a fixed-view run."""
import json
from pathlib import Path
import struct
import sys
import numpy as np
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from bake_outer import VERTEX
import archive_io

def prepare(inputs,work,mode):
    camera=json.loads((inputs/'camera.json').read_text())
    eye=np.array(camera['eye'],dtype='f8')
    block=np.floor(eye).astype('i4')
    anchor=(int(eye[0])//16*16-(102400 if mode=='rebuild' else 1024000),64,int(eye[2])//16*16)
    if tuple(eye)!=(3072.5,151.999999881,512.5) or (camera['width'],camera['height'])!=(960,540):
        raise ValueError('Expected the locked 960x540 test camera')
    (work/'finish-view.bin').write_bytes(struct.pack('<4i4f4i',*block,0,*(block-eye),0,*anchor,0))
    np.asarray([camera['rotation'],camera['projection']],'<f4').tofile(work/'matrices.bin')
    boxes=json.loads((inputs/'boxes.json').read_text()) if mode=='rebuild' else []
    np.asarray(boxes,'<i4').tofile(work/'boxes.bin')
    rows=archive_io.read(inputs/'native-patches.pxm')[2] if mode=='rebuild' else []
    descriptors=bytearray();vertices=bytearray();indices=bytearray()
    for key,layer,n,width,v,ix in rows:
        if layer not in (0,1) or n%3 or width not in (2,4):raise ValueError('Unexpected native patch')
        descriptors.extend(struct.pack('<3i5I',*archive_io.origin(key),layer,len(indices)//12,n//3,len(vertices)//VERTEX.itemsize,len(indices)//4))
        vertices.extend(v)
        indices.extend(np.frombuffer(ix,'<u'+str(width)).astype('<u4').tobytes())
    for name,data in [('ranges',descriptors),('vertices',vertices),('indices',indices)]:
        (work/('native-'+name+'.bin')).write_bytes(data)
