"""Associate reference or proxy framebuffer differences with GPU patch IDs."""
import argparse
import json
from pathlib import Path

import numpy as np
from merge_projected import camera_at


def reject_different(samples, id_capture, count, size, colour_only=False):
    rejected = np.zeros(count+1,bool)
    unassigned = 0
    disagreement = 0
    for suffix in ['']+[f'-s{i}' for i in range(16)]:
        if camera_at(str(samples)+suffix)!=camera_at(str(id_capture)+suffix):
            raise ValueError('Incompatible diagnostic camera')
        for stage in ['OPAQUE','TRANSLUCENT']:
            def load(prefix,label,ext):
                return np.fromfile(f'{prefix}{suffix}-{stage}-{label}.{ext}','<u4')
            changed = np.zeros(size[0]*size[1],bool)
            for ext in (['rgba'] if colour_only else ['rgba','f32']):
                changed |= load(samples,'original',ext)!=load(samples,'proxy',ext)
            assigned = np.zeros(changed.sum(),bool)
            for label in ['original','proxy']:
                ids = load(id_capture,label,'rgba')[changed]
                bits = ids & 0x7fffff
                valid = ((ids & 0xff800000)==0xff800000) & (bits<=count) & (bits!=0)
                rejected[bits[valid]] = True
                assigned |= valid
                disagreement += np.count_nonzero(load(samples,label,'f32')[changed]!=load(id_capture,label,'f32')[changed])
            unassigned += np.count_nonzero(~assigned)
    result = (np.flatnonzero(rejected)-1).tolist()
    print('Excluded',len(result),'groups. Unassigned failing samples',unassigned,'diagnostic depth mismatches on failing samples',disagreement)
    return result


if __name__=='__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('plan',type=Path)
    p.add_argument('pair',type=Path)
    p.add_argument('ids',type=Path)
    p.add_argument('output',type=Path)
    p.add_argument('--colour-only',action='store_true')
    args = p.parse_args()
    plan = json.loads(args.plan.read_text())
    count = len(plan['patches'])
    args.output.write_text(json.dumps(reject_different(args.pair,args.ids,count,plan['size'],args.colour_only)))
