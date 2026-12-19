"""Verify that a second cold solve retains every draw chunk and its ordered model bytes."""
from pathlib import Path
import argparse, json
import numpy as np

class Region:
    def __init__(self, root):
        self.report=json.loads((root/'result.json').read_text())
        self.projection=(root/'projection.bin').read_bytes()
        chunks=np.fromfile(root/'chunks.bin','<i4').reshape(-1,2)
        draw=np.fromfile(root/'far.bin','u1')
        if len(draw)!=len(chunks) or np.any(draw>1):
            raise ValueError('Invalid chunk ownership')
        self.ranges={tuple(c):slice(0,0) for c in chunks[draw>0]}
        if not self.ranges or len(self.ranges)!=self.report['draw_chunks']:
            raise ValueError('Missing draw chunks')
        if (root/'quads.bin').stat().st_size!=128*self.report['quads']:
            raise ValueError('Incomplete quad stream')
        self.quads=np.memmap(root/'quads.bin','<i4','r').reshape(-1,32)
        starts=[0]
        # Stream through section origins, preserving the original order
        # within each column. No raster or reference data enters this check.
        for i in range(1,len(self.quads),262144):
            part=self.quads[i-1:i+262144]
            changed=(part[1:,0]!=part[:-1,0]) | (part[1:,2]!=part[:-1,2])
            starts.extend(i+np.flatnonzero(changed))
        starts.append(len(self.quads))
        for start,end in zip(starts,starts[1:]):
            x,_,z=self.quads[start,:3]
            key=x//16,z//16
            if key not in self.ranges or self.ranges[key].stop:
                raise ValueError('Unexpected or repeated draw chunk')
            self.ranges[key]=slice(start,end)

def compare(smaller, larger):
    if smaller.report['seed']!=larger.report['seed'] or smaller.projection!=larger.projection:
        raise ValueError('Seed, projection, viewport and filtering mode must agree')
    if not smaller.ranges.keys()<=larger.ranges.keys():
        raise ValueError('The larger solve is missing requested draw chunks')
    changed=[]
    for key,span in smaller.ranges.items():
        if not np.array_equal(smaller.quads[span],larger.quads[larger.ranges[key]]):
            changed.append(tuple(map(int,key)))
    return dict(draw_chunks=len(smaller.ranges),quads=len(smaller.quads),changed_chunks=len(changed),changed_coordinates=changed)

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('smaller',type=Path)
    parser.add_argument('larger',type=Path)
    args=parser.parse_args()
    report=compare(Region(args.smaller),Region(args.larger))
    print(json.dumps(report,indent=2))
    raise SystemExit(int(report['changed_chunks']!=0))
