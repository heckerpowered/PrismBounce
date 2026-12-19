"""Read a local fixed-view section snapshot and append verified outer ranges."""
from pathlib import Path
import struct
import zlib
from bake_outer import RANGE, VERTEX, VIEW_BYTES
from projected_faces import origin

def read(path):
    raw=memoryview(zlib.decompress(path.read_bytes()))
    if raw[:4]==b'PXV1':raw=raw[VIEW_BYTES:]
    if raw[:5]!=b'PXT1\0':raise ValueError('Expected a default-material triangle snapshot')
    h=7+int.from_bytes(raw[5:7],'big')
    radius,count=struct.unpack_from('>ii',raw,h)
    table_end=h+8+count*RANGE.size
    vstart=table_end+4
    vbytes=struct.unpack_from('>I',raw,table_end)[0]
    istart=vstart+vbytes+4
    ibytes=struct.unpack_from('>I',raw,istart-4)[0]
    if len(raw)!=istart+ibytes:raise ValueError('Incomplete geometry')
    rows=[]
    for k,l,n,w,v,ix,nv in RANGE.iter_unpack(raw[h+8:table_end]):
        if min(n,v,ix,nv)<0 or w not in (0,2,4) or v+nv*VERTEX.itemsize>vbytes or ix+n*w>ibytes:raise ValueError('Invalid draw range')
        rows.append((k,l,n,w,raw[vstart+v:vstart+v+nv*VERTEX.itemsize],raw[istart+ix:istart+ix+n*w]))
    return bytes(raw[:h]),radius,rows

def write(header,radius,rows,path,wrapper=b''):
    if len({r[:2] for r in rows})!=len(rows):raise ValueError('Overlapping draw ranges')
    table=bytearray();vertices=bytearray();indices=bytearray()
    for k,l,n,w,v,ix in rows:
        indices.extend(bytes(-len(indices)%4))
        table.extend(RANGE.pack(k,l,n,w,len(vertices),len(indices),len(v)//VERTEX.itemsize))
        vertices.extend(v);indices.extend(ix)
    import tempfile
    with tempfile.NamedTemporaryFile(dir=path.parent,delete=False) as file:
        temp=Path(file.name)
        try:
            encoder=zlib.compressobj(4)
            for part in (wrapper,header,struct.pack('>ii',radius,len(rows)),table,struct.pack('>I',len(vertices)),vertices,struct.pack('>I',len(indices)),indices):
                file.write(encoder.compress(part))
            file.write(encoder.flush());file.close();temp.replace(path)
        finally:temp.unlink(missing_ok=True)
