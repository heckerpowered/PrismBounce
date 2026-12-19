"""Serialize the fresh GL draw ranges for the Minecraft comparison."""
from collections import defaultdict
from pathlib import Path
import struct,sys
import numpy as np
root=Path(__file__).resolve().parent
sys.path.insert(0,str(root.parent))
from archive_io import write
from bake_outer import packed_origin
def export(source,target,header):
    buf=memoryview(source.read_bytes())
    assert buf[:4]==b'PBC1'
    runs=struct.unpack_from('<I',buf,4)[0];p=8
    by_origin=defaultdict(list)
    for _ in range(runs):
        nr,nv=struct.unpack_from('<II',buf,p);p+=8
        table=np.frombuffer(buf[p:p+nr],'<i4').reshape(-1,5);p+=nr
        vertices=buf[p:p+nv];p+=nv
        assert np.all(table[:,4]>=0) and sum(table[:,4])*28==nv
        for x,y,z,start,n in table:
            if n:
                assert start>=0 and (start+n)*28<=nv and n%3==0
                by_origin[int(x),int(y),int(z)].append(vertices[start*28:(start+n)*28])
    assert p==len(buf)
    rows=[]
    for (x,y,z),parts in by_origin.items():
        v=b''.join(parts);n=len(v)//28;width=2 if n<=65536 else 4
        rows.append((packed_origin(x,y,z),0,n,width,v,np.arange(n,dtype='<u'+str(width)).tobytes()))
    write(header.read_bytes(),125000,rows,target)
    print('generated section draw ranges',len(rows),'new triangles',sum(r[2]//3 for r in rows))
if __name__=='__main__':export(Path(sys.argv[1]),Path(sys.argv[2]),Path(sys.argv[3]))
