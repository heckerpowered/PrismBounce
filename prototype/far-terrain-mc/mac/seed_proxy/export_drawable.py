"""Serialize the completed GPU vertex and index spans without altering their geometry."""
import argparse
from pathlib import Path
import struct
import sys
import zlib
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from bake_outer import VERTEX, VIEW_BYTES, packed_origin
import archive_io

DRAW=struct.Struct('<IIIiII3iI')
def ranges(path):
    raw=memoryview(path.read_bytes());start=4+2*DRAW.size
    if len(raw)<start or raw[:4]!=b'PXD1':raise ValueError('Incomplete GPU drawable')
    rows=[]
    for layer in range(2):
        count,instances,_,_,_,n,x,y,z,failed=DRAW.unpack_from(raw,4+layer*DRAW.size)
        end=start+n*VERTEX.itemsize
        if failed or instances!=1 or count%3 or end+count*4>len(raw):raise ValueError('Invalid draw descriptor')
        if count:rows.append((packed_origin(x,y,z),layer,count,4,raw[start:end],raw[end:end+count*4]))
        start=end+count*4
    if start!=len(raw):raise ValueError('Trailing draw data')
    return rows

def write_snapshot(drawable,base,target,delta=None):
    extra=ranges(drawable)
    header,_,inner=archive_io.read(base)
    if delta:archive_io.write(header,125000,extra,delta)
    wrapper=zlib.decompress(base.read_bytes())[:VIEW_BYTES] if target.suffix=='.pxv' else b''
    if wrapper and wrapper[:4]!=b'PXV1':raise ValueError('Missing locked camera')
    archive_io.write(header,125000,inner+extra,target,wrapper)

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    for key in ('drawable','base','target'):parser.add_argument(key,type=Path)
    parser.add_argument('--delta',type=Path)
    args=parser.parse_args()
    write_snapshot(args.drawable,args.base,args.target,args.delta)
