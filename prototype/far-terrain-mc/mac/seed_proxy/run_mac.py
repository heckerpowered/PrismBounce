"""Generate and archive a drawable locked-camera terrain proxy on Apple Silicon."""
import argparse
import json
from pathlib import Path
import subprocess
import sys
from time import perf_counter

from export_drawable import write_snapshot
from finish_inputs import prepare

def main():
    here=Path(__file__).resolve().parent
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode',choices=('extend','rebuild'))
    parser.add_argument('output',type=Path)
    parser.add_argument('--inputs',type=Path,default=here.parent/'inputs')
    parser.add_argument('--router',type=Path,default=here/'metal/generated')
    args=parser.parse_args()
    out=args.output.resolve()
    inputs=args.inputs.resolve()
    camera=json.loads((inputs/'camera.json').read_text())
    if int(camera['seed'])!=123456789 or camera['engine']!='Minecraft Java 26.3':
        parser.error('The bundled inner captures require their original stock 26.3 seed and view')
    start=perf_counter()
    out.mkdir(exist_ok=True,parents=True)
    work=out/(args.mode+'-grid')
    subprocess.run([sys.executable,here/'metal/grid_input.py',inputs,work,args.mode],check=True)
    prepare(inputs,work,args.mode)
    name='metal-'+args.mode
    drawable=out/(name+'.pxd')
    result=subprocess.run([here/'metal/grid-metal',args.router.resolve(),str(camera['seed']),work,drawable,'--drawable'],text=True,capture_output=True)
    if result.returncode:raise SystemExit(result.stderr)
    generation=json.loads(result.stdout)
    (work/'times.json').write_text(json.dumps(generation,indent=2))
    before_archive=perf_counter()
    write_snapshot(drawable,inputs/(args.mode+'-base.pxv'),out/(name+'.pxv'),out/(name+'-delta.pxm'))
    report=dict(generation=generation,snapshot_write_s=perf_counter()-before_archive,total_wall_s=perf_counter()-start)
    (out/(name+'-finish.json')).write_text(json.dumps(report,indent=2))
    print(json.dumps(report,indent=2))

if __name__=='__main__':main()
