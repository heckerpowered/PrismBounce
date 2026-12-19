"""Check both local meshes against the independently placed stock Java blocks and models."""
import json,sys
from pathlib import Path
import numpy as np
d=Path(sys.argv[1])
ref=np.fromfile(d/'grove-oracle/expected.bin',dtype=[('header','>i4',(5,)),('block','u1',(1296,))]);n=len(ref)
gpu=(d/'grove-final.bin').read_bytes()
assert len(gpu)==1316*n and n>0
header=np.frombuffer(gpu,'<i4',5*n).reshape(n,5)
block=np.frombuffer(gpu,'u1',offset=n*20).reshape(n,1296)
a=np.fromfile(d/'geometry-ref.be','>u4').reshape((-1,25));b=np.fromfile(d/'model-quads.bin','<u4').reshape((-1,25))
out={'samples':n,'header_differences':int((ref['header']!=header).sum()),'block_cells':int(block.size),'different_blocks':int((ref['block']!=block).sum()),'reference_quads':len(a),'gpu_quads':len(b),'quad_mismatches':int((a!=b).any(axis=1).sum()) if a.shape==b.shape else None}
print(json.dumps(out,indent=2))
if any(out[k]!=0 for k in ['header_differences','different_blocks','quad_mismatches']): raise SystemExit(1)
