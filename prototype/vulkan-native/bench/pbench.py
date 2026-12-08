"""Strict analysis of the unified native Vulkan benchmark log."""
from argparse import ArgumentParser
import json, math
from pathlib import Path
from statistics import median

def stats(values, divisor=1):
    v=sorted(x/divisor for x in values)
    if not v: return None
    return dict(n=len(v),p50=median(v),p95=v[math.ceil(.95*len(v))-1],max=v[-1])

def parse(text,warmup=10,minimum=20,required=()):
    present={}; gpu={}; allocations={}; sizes={}; submits={}; publications={}; closed=[]
    for raw in text.splitlines():
        marker=raw.find("PBENCH ")
        if marker<0: continue
        items=raw[marker+7:].split()
        if not items: continue
        kind=items[0]
        args=dict(a.split("=",1) for a in items if "=" in a)
        if kind=="present":
            i=int(args["frame"])
            if i in present: raise ValueError(f"Duplicate Present for frame {i}")
            present[i]=(int(args["app_interval_ns"]),int(args["app_frame_cpu_span_ns"]))
        elif kind=="gpu":
            key=int(args["frame"]),args["stage"]
            if key in gpu: raise ValueError(f"Duplicate GPU bracket {key}")
            gpu[key]=int(args["duration_ns"])
            if gpu[key]<0: raise ValueError(f"Invalid timestamp {key}")
        elif kind.startswith("frame="):
            i=int(args["frame"])
            sizes[i]=int(args["width"]),int(args["height"])
            allocations[i]=int(args["renderer_owned_vk_bytes"])
        elif kind in {"as_submit","as_publish"}:
            g,n=int(args["generation"]),int(args["sections"])
            dst=submits if kind=="as_submit" else publications
            if g in dst or n<1: raise ValueError("Invalid empty or duplicate AS generation")
            dst[g]=(n,args.get("queue"))
        elif kind=="closed": closed.append(args)
    if len(closed)!=1: raise ValueError("Require exactly one closed renderer run")
    if int(closed[0]["missed_samples"]): raise ValueError("Renderer lost benchmark samples")
    if set(present)!=set(range(1,int(closed[0]["frames"])+1)): raise ValueError("Incomplete Present sequence")
    warm={i for i in present if i>warmup}
    if len(warm)<minimum: raise ValueError("Not enough post-warmup Present records")
    extents={size for i,size in sizes.items() if i in warm}
    if len(extents)>1: raise ValueError("Resolution changed inside capture")
    for name in required:
        if name not in {s for i,s in gpu if i in warm}: raise ValueError(f"{name} not observed after warmup")
    if any(g not in submits or submits[g][0]!=n for g,(n,_) in publications.items()):
        raise ValueError("Publication has no matching AS submit")
    stages={}
    for name in sorted({s for i,s in gpu}):
        live=[ns for (i,s),ns in gpu.items() if s==name and (i in warm or s=="AS_INITIAL")]
        if live: stages[name]=stats(live,1e6)
    return dict(frames=len(present),warm_frames=len(warm),extent=next(iter(extents),None),
                present_interval_ms=stats([present[i][0] for i in warm if present[i][0]>0],1e6),
                frame_start_to_present_call_ms=stats([present[i][1] for i in warm],1e6),
                gpu_brackets_ms=stages,renderer_tracked_allocations_bytes=stats([allocations[i] for i in warm if i in allocations]),
                as_compute_jobs=sum(q=="compute" for _,q in submits.values()),
                as_graphics_jobs=sum(q=="graphics" for _,q in submits.values()),
                as_published=len(publications),
                actual_async_scene_result=any(q=="compute" and g in publications for g,(_,q) in submits.items()))

if __name__=="__main__":
    p=ArgumentParser(description=__doc__)
    p.add_argument("log",type=Path)
    p.add_argument("--warmup",type=int,default=10)
    p.add_argument("--min-samples",type=int,default=20)
    p.add_argument("--require-gpu",action="append",default=[])
    p.add_argument("--require-async-publication",action="store_true")
    a=p.parse_args()
    r=parse(a.log.read_text(encoding="utf-8",errors="replace"),a.warmup,a.min_samples,a.require_gpu)
    if a.require_async_publication and not r["actual_async_scene_result"]:
        p.error("no nonempty compute-queue generation was published; not an async scene test")
    print(json.dumps(r,indent=2))
