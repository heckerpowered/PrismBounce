"""Cold fixed-view near generator. The reference and its section list are never inputs."""
from pathlib import Path
import argparse, csv, subprocess, sys, time, json
import numpy as np

here=Path(__file__).resolve().parent
# Carving addresses twelve 32-bit words per column with a signed index.
# Column-buffer byte offsets are size_t. Device limits apply separately.
MAX_TILES = np.iinfo(np.int32).max // (256*12)

def view_inputs(args):
    matrices=np.fromfile(args.view/'matrices.bin','<f4')
    eye=np.fromfile(args.view/'eye.bin','<f4')
    camera=np.fromfile(args.view/'camera.bin','<f4')
    if matrices.size!=32 or eye.size!=8 or camera.size!=24 or not all(np.isfinite(a).all() for a in (matrices,eye,camera)):
        raise ValueError('Expected finite camera matrices and split eye coordinates')
    location=eye[:3].astype(float)-eye[4:7]
    if not np.array_equal(location.astype('f4'),camera[16:19]):
        raise ValueError('Inconsistent camera coordinates')
    width,height=args.viewport
    if min(width,height)<1 or width*height*17>=2**32:
        raise ValueError('Unsupported depth buffer dimensions')
    if (args.view/'native-depth.bin').stat().st_size!=width*height*17*4:
        raise ValueError('Missing one or more foreground depth planes')
    layout=np.array([width,height,17,0 if args.unfiltered else 7 if args.sample_bounds else 3 if args.solid_bounds else 1],'<u4')
    (args.output/'projection.bin').write_bytes(matrices.tobytes()+eye.tobytes()+layout.tobytes())
    limit=float(camera[19]) if args.world_radius_blocks is None else args.world_radius_blocks
    radius=limit if args.radius_blocks is None else args.radius_blocks
    if not np.isfinite(limit) or not 0<radius<=limit:
        raise ValueError('The requested radius must be inside the supplied generation domain')
    if args.camera_chunks is None:
        core=camera_domain(location,matrices,limit,width,height,args.sector_inner_blocks)
    else:
        core=set(map(tuple,np.loadtxt(args.camera_chunks,dtype=int,ndmin=2).tolist()))
    return core,location[[0,2]],radius,limit

def horizontal_sector(clip):
    """Unwrap the horizontal cone around its central ray, including across north."""
    # The map from a convex frustum section to XZ is linear before
    # perspective division. Positive scale does not change the bearing.
    ndc = np.array([[x, y, 0., 1.] for x in (-1, 1) for y in (-1, 1)] + [[0., 0., 0., 1.]])
    rays = np.linalg.solve(clip, ndc.T).T
    if np.any(rays[:, 3] <= 0) or np.any(np.linalg.norm(rays[:, [0, 2]], axis=1) == 0):
        return 0., -np.pi, np.pi
    angles = np.arctan2(rays[:, 0], rays[:, 2])
    center = angles[-1]
    delta = angles[:-1] - center
    delta = np.arctan2(np.sin(delta), np.cos(delta))
    # Looking down or up can put the vertical axis inside the frustum.
    if np.ptp(delta) >= np.pi:
        return 0., -np.pi, np.pi
    return center, delta.min(), delta.max()


def camera_domain(eye,matrices,radius,width,height,sector_inner=None):
    # Traverse the positive half-spaces of the camera frustum. Bound every
    # possible block height, not the height at four generated terrain corners.
    rotation,projection=matrices.astype(float).reshape(2,4,4)
    clip=projection.T@rotation.T
    if sector_inner is not None:
        if not np.isfinite(sector_inner) or sector_inner < 0:
            raise ValueError('Expected a finite nonnegative sector inner radius')
        center, left, right = horizontal_sector(clip)
    planes=np.array([clip[3]*(1+2/size)+sign*clip[axis] for axis,size in enumerate((width,height)) for sign in (-1,1)])
    # Allow offset plants on either side of the chunk. NDC is expanded by
    # one pixel above to include all subpixel view offsets and edge rounding.
    support=np.abs(planes[:,:3])@np.array([9.,193.,9.])
    xz=eye[[0,2]]
    low=np.floor((xz-radius-16)/16).astype(int)
    high=np.ceil((xz+radius+16)/16).astype(int)
    if np.prod(high-low+1)>np.iinfo(np.uint32).max//4:
        raise ValueError('The dense chunk lookup cannot cover this domain')
    result=set()
    xs=np.arange(low[0],high[0]+1)
    centers=np.ones((len(xs),4))
    centers[:,0]=16*xs+8-eye[0]
    centers[:,1]=128-eye[1]
    for z in range(low[1],high[1]+1):
        centers[:,2]=16*z+8-eye[2]
        distance = np.hypot(centers[:, 0], centers[:, 2])
        padding = np.sqrt(128.)
        active = distance <= radius + padding
        if sector_inner is None:
            active &= np.all(centers@planes.T+support>=0,axis=1)
        else:
            # The ordered reference uses the whole inner disk and the
            # horizontal frustum sector outside it. Include intersecting
            # chunk bounding circles, regardless of their terrain height.
            angle = np.arctan2(centers[:, 0], centers[:, 2]) - center
            angle = np.arctan2(np.sin(angle), np.cos(angle))
            spread = np.arcsin(padding / np.maximum(distance, padding))
            active &= (distance <= sector_inner + padding) | ((angle + spread >= left) & (angle - spread <= right))
        result.update((int(x),z) for x in xs[active])
        if len(result)>MAX_TILES:
            raise ValueError('Carving exceeds the single-region index range')
    return result

def neighborhood(mask, reach):
    """Square dilation on the bounded chunk lattice, without wraparound."""
    rows = mask.copy()
    for d in range(1, reach + 1):
        rows[:, d:] |= mask[:, :-d]
        rows[:, :-d] |= mask[:, d:]
    result = rows.copy()
    for d in range(1, reach + 1):
        result[d:] |= rows[:-d]
        result[:-d] |= rows[d:]
    return result


def dependencies(world, draw):
    # Invert the original Z,X order. Each writer sees its own tile and
    # the eight neighbors. All writers have a one-tile border in this mask.
    # Light propagation, AO and biome tint need at most two extra chunks.
    required = neighborhood(draw, 2) & world
    z, x = np.nonzero(world)
    for row, col in zip(z[::-1], x[::-1]):
        block = np.s_[row-1:row+2, col-1:col+2]
        if required[block].any():
            required[block] = world[block]
    # Include vein origins, height tests and biome zoom. Carver sources
    # are enumerated separately by the GPU.
    return neighborhood(required, 3) & world


def domain(root, core, native, eye, radius, limit, ray_context=False):
    if not core:
        raise ValueError('Empty camera domain')
    positions = np.array(list(core), dtype=np.int64)
    # Three chunks for original features, one more for their read halo.
    low, high = positions.min(axis=0) - 4, positions.max(axis=0) + 4
    nx, nz = high - low + 1
    if int(nx) * int(nz) > np.iinfo(np.uint32).max // 4:
        raise ValueError('Chunk lookup exceeds the single-region address budget')
    owned = np.loadtxt(native, dtype=np.int64, ndmin=2) - low
    owned = owned[np.all((owned >= 0) & (owned < [nx, nz]), axis=1)]
    x, z = (positions - low).T
    core_mask = np.zeros((nz, nx), bool)
    core_mask[z, x] = True
    distance = np.linalg.norm(positions.astype(float)*16 + 8 - eye, axis=1)
    draw = np.zeros_like(core_mask)
    draw[z, x] = distance <= radius + np.sqrt(128.)
    draw[owned[:, 1], owned[:, 0]] = False
    if not draw.any():
        raise ValueError('No far chunks at this radius')
    world = neighborhood(core_mask, 3)
    writers = dependencies(world, draw) if radius < limit else world
    # nonzero traverses rows first, preserving the fixed Z,X writer order.
    z, x = np.nonzero(neighborhood(writers, 1))
    if len(x) > MAX_TILES:
        raise ValueError('Carving exceeds the single-region index range')
    chunks = (np.column_stack((x, z)) + low).astype('<i4')
    mn = chunks.min(axis=0)
    nx, nz = chunks.max(axis=0) - mn + 1
    lookup = np.full((nz, nx), -1, '<i4')
    lookup[chunks[:, 1]-mn[1], chunks[:, 0]-mn[0]] = np.arange(len(chunks))
    chunks.tofile(root/'chunks.bin')
    lookup.tofile(root/'lookup.bin')
    np.array([*mn, nx, nz], '<i4').tofile(root/'domain.bin')
    draw[z, x].astype('u1').tofile(root/'far.bin')
    writers[z, x].astype('u1').tofile(root/'writers.bin')
    # Ray context closes mountains cut by the native footprint. It never
    # adds a second copy to the raster stream.
    rays = draw.astype('u1')
    if ray_context:
        x0, z0 = owned.T
        rays[z0, x0] = core_mask[z0, x0].astype('u1') * 2
    rays[z, x].tofile(root/'ray-domain.bin')
    return int(draw.sum()), int(world.sum()), len(chunks)


def unhandled_features(root,assets):
    # A registry match indicates possible influence only. It cannot prove
    # placement, screen visibility or completeness of a supported feature.
    missing=np.fromfile(root/'unhandled.bin','<u4').reshape(-1,4)
    names={int(i):name for line in (assets/'indices.txt').read_text().splitlines() for step,i,name in [line.split()] if step=='9'}
    if max(names)>=128:
        raise ValueError('Feature registry exceeds the GPU mask size')
    union=np.bitwise_or.reduce(missing,axis=0)
    return [names[i] for i in range(128) if (int(union[i//32])>>(i%32))&1]

def climate_profile(graph):
    """Prove the paired depth tables in this router before using the fast path."""
    data=np.fromfile(graph/'tree.bin','<i4')
    nodes=data[2:2+17*data[1]].reshape(-1,17)
    leaves=np.flatnonzero(nodes[:,16]>=0)
    points=leaves[nodes[leaves,4]==nodes[leaves,11]]
    values,counts=np.unique(nodes[points,4],return_counts=True)
    fallback=np.array([0,0,-1],'<i4')
    if len(values)<2:
        return fallback
    a,b=values[np.argsort(-counts)[:2]]
    def table(depth):
        rows=nodes[points[nodes[points,4]==depth]]
        keys=np.delete(rows,(4,11,14,15),axis=1)
        return keys[np.lexsort(keys.T)]
    if not np.array_equal(table(a),table(b)):
        return fallback
    paired=points[np.isin(nodes[points,4],[a,b])]
    other=np.setdiff1d(leaves,paired)
    if len(other)>8:
        return fallback
    return np.array([a,b,len(other),*other],'<i4')


def draw_inputs(root,foreground):
    """Distance ranks depend on the camera and section coordinates only."""
    chunks=np.fromfile(root/'chunks.bin','<i4').reshape(-1,2)
    live=np.fromfile(foreground/'live.tbl','<i4').reshape(-1,6)
    eye=np.fromfile(root/'projection.bin','<f4',count=8,offset=128).astype(float)
    location=eye[:3]-eye[4:7]
    if len(live):
        count=np.cumsum(live[:,4],dtype=np.int64)
        if np.any(live[:,3]!=3) or np.any(live[:,4]<=0) or not np.array_equal(count-live[:,4],live[:,5]) or count[-1]*112!=(foreground/'live.vbo').stat().st_size:
            raise ValueError('Expected only contiguous live water draws')
        for name in ('live.tbl','live.vbo'):
            (root/name).symlink_to((foreground/name).resolve(strict=True))
    # Live sections precede the archive on ties. Enumerate the archive
    # in X, Z, Y order first, then stable-sort once by squared distance.
    order = np.lexsort((chunks[:, 1], chunks[:, 0]))
    sections = np.arange(24)
    distance_xz = (chunks[order]*16 + 8 - location[[0, 2]])**2
    distance_y = (sections*16 - 56 - location[1])**2
    distances = distance_xz[:, :1] + distance_y + distance_xz[:, 1:]
    live_distances = np.sum((live[:, :3] + 8 - location)**2, axis=1)
    ordered = np.concatenate((distances.size + np.arange(len(live)), (order[:, None]*24 + sections).ravel()))
    sorted_indices = np.argsort(np.concatenate((live_distances, distances.ravel())), kind='stable')
    ranks = np.empty(len(ordered), '<u4')
    ranks[ordered[sorted_indices]] = np.arange(len(ordered))
    ranks.tofile(root/'draw-ranks.bin')
    return int(live[:,4].sum())


def execute(command,start):
    # Observe device completion before any verification archive is written.
    # The parent clock includes all seed and camera preparation, process
    # startup and runtime library compilation. The C++ build precedes it.
    markers={'REGION_READY':'seed_to_near_buffers_s','NEAR_GL_READY':'seed_to_near_gl_s','HORIZON_READY':'seed_to_horizon_gl_s','FIRST_FRAME':'seed_to_first_frame_s','REDUCED_READY':'seed_to_reduced_s'}
    times={'input_preparation_s':time.perf_counter()-start}
    with subprocess.Popen(command,stdout=subprocess.PIPE,text=True) as child:
        for line in child.stdout:
            if line.strip() in markers:
                times[markers[line.strip()]]=time.perf_counter()-start
            print(line,end='',flush=True)
        status=child.wait()
    if status:
        raise subprocess.CalledProcessError(status,command)
    return times


def stream_times(root,markers,horizon):
    with (root/'timings.csv').open() as f:
        timing={row['stage']:row for row in csv.DictReader(f)}
    duration=markers['seed_to_horizon_gl_s' if horizon else 'seed_to_near_buffers_s']
    export=float(timing['store']['wall_ms'])/1000
    compute=sum(float(v['metal_ms']) for v in timing.values())/1000
    # Compilation of later kernels overlaps the earlier GPU commands.
    # Pipeline wall times contain only the residual wait at first use.
    startup=sum(float(v['wall_ms']) for k,v in timing.items() if k=='library' or k.startswith('pipeline.'))/1000
    return dict(**markers,seed_to_drawable_s=duration,near_metal_commands_s=compute,near_library_and_pipeline_wait_s=startup,diagnostic_export_s=export)


def run(args):
    root=args.output
    root.mkdir(parents=True,exist_ok=False)
    near=args.near
    flags=['xcrun','clang++','-std=c++20','-O2','-fobjc-arc','-fno-objc-msgsend-selector-stubs','-mmacosx-version-min=15']
    if args.horizon:
        if not args.draw_stream or args.ray_atlas or args.dump_columns:
            raise ValueError('Use --draw-stream with --horizon and measure ray queries and diagnostics separately')
        kernels=args.horizon_kernels or near.parent
        flags+=['-DFAR_HORIZON','-I'+str(kernels),'-I'+str(args.samples or near.parents[1]/'samples')]
        (root/'horizon-kernels').symlink_to(kernels.resolve(strict=True),target_is_directory=True)
    # Keep a kernel override and its dispatch ABI together. In particular
    # horizon.h must come from the same directory as horizon.metal.
    flags+=['-I'+str(near.parent)]
    subprocess.run([*flags,here/'region.mm','-framework','OpenGL','-framework','Metal','-framework','Foundation','-o',root/'region'],check=True)
    start=time.perf_counter()
    from region_lattice import lattice_program
    lattice_program(args.graph,root)
    climate_profile(args.graph).tofile(root/'climate.bin')
    core,eye,radius,limit=view_inputs(args)
    draw_chunks,world_chunks,solved_chunks=domain(root,core,args.native_footprint,eye,radius,limit,args.ray_context)
    domain_ready=time.perf_counter()
    live_quads=draw_inputs(root,args.draw_stream) if args.draw_stream else 0
    ranks_ready=time.perf_counter()
    if args.horizon:
        from region_horizon import configure
        horizon=configure(root,args.view,args.horizon,args.draw_stream,radius)
    ray_args=[]
    if args.ray_atlas:
        import re
        atlas=args.ray_atlas
        parsed=re.fullmatch(r'atlas1-0-(\d+)-(\d+)',atlas.name)
        if not parsed:
            raise ValueError('Use the captured base RGBA atlas atlas1-0-WIDTH-HEIGHT')
        w,h=map(int,parsed.groups())
        if not w or not h or atlas.stat().st_size!=4*w*h:
            raise ValueError('Invalid atlas length')
        inputs=root/'ray-input'
        inputs.mkdir()
        np.array([w,h],'<u4').tofile(inputs/'dimensions.bin')
        (inputs/'texels.bin').symlink_to(atlas.resolve(strict=True))
        if args.ray_queries:
            (inputs/'queries.bin').symlink_to(args.ray_queries.resolve(strict=True))
        ray_args=[inputs,'1' if args.ray_only else '0']
    elif args.ray_only or args.ray_queries:
        raise ValueError('Ray queries require --ray-atlas')
    options=int(args.dump_columns)+2*int(args.parallel_decoration)+4*int(bool(args.draw_stream))+8*int(args.dense_horizon)
    markers=execute([root/'region',args.graph,near,args.assets,args.view,str(args.seed),root,here,str(options),*ray_args],start)
    if args.ray_atlas:
        from PIL import Image
        for name in ('direct','indirect'):
            values=np.fromfile(root/(name+'.bin'),'<f4').reshape(args.viewport[1],args.viewport[0],4)
            if not np.isfinite(values).all():
                raise ValueError('Nonfinite path contribution')
            color=np.power(np.clip(values[:,:,:3],0,1),1/2.2)
            Image.fromarray(np.rint(color*255).astype('u1')).save(root/(name+'.png'))
            if name=='indirect':
                Image.fromarray((values[:,:,3]==0).astype('u1')*255).save(root/'unresolved.png')
        if args.ray_only:
            return
    if args.draw_stream:
        size=(root/'source.vbo').stat().st_size
        if size%112:
            raise ValueError('Partial quad in the drawable stream')
        total=size//112-live_quads
        page_count=0
    else:
        total,page_count=serialize(root,near,args.header)
    stats=np.fromfile(root/'stats.bin','<u4').reshape(-1,4).sum(axis=0)
    kept,proposed,fallback=map(int,np.fromfile(root/'coverage.bin','<u4'))
    if kept!=total:raise ValueError('Incomplete model output')
    coverage=dict(proposed=proposed,restored=bool(fallback),removed=0 if fallback else proposed,phases=17 if proposed else 0)
    report=dict(coverage=coverage,seed=args.seed,world_radius_blocks=limit,world_chunks=world_chunks,solved_chunks=solved_chunks,radius_blocks=radius,draw_chunks=draw_chunks,projection_filter=not args.unfiltered,solid_bounds=(args.solid_bounds or args.sample_bounds) and not args.unfiltered,sample_bounds=args.sample_bounds and not args.unfiltered,columns=(root/'chunks.bin').stat().st_size//8*256,quads=total,pages=page_count,decoration_counters=dict(zip(('conifers','broadleaf','cover_overflows','simplified_tree_attempts'),stats.tolist())))
    report['sampled_metal_allocation_bytes']=int(np.fromfile(root/'allocation.bin','<u8').item())
    if args.sector_inner_blocks is not None:
        report['sector_inner_blocks']=args.sector_inner_blocks
    if args.draw_stream:
        report.update(stream_times(root,markers,args.horizon),domain_s=domain_ready-start,draw_ranks_s=ranks_ready-domain_ready,live_quads=live_quads,draw_ranges=(root/'source.tbl').stat().st_size//24)
    else:
        report['seed_to_serialized_near_s']=time.perf_counter()-start
    if args.horizon:
        report['outer_domain']=horizon
        report['outer_solver']='dense' if args.dense_horizon else 'sparse'
        report['outer']=json.loads((root/'horizon.json').read_text())
        report['first_frame_vs_its_source']=json.loads((root/'first-frame.json').read_text())
    report['unhandled_vegetation_features']=unhandled_features(root,args.assets)
    report['vanilla_equivalence']='unverified'
    (root/'result.json').write_text(json.dumps(report,indent=2))
    print(report,flush=True)


def serialize(root,near,header):
    sys.path[:0]=[str(near.parents[1]),str(near.parents[2])]
    from archive_io import write
    from bake_outer import packed_origin
    quads=np.memmap(root/'quads.bin',dtype='<u4',mode='r').reshape(-1,32)
    order=np.lexsort((quads[:,3],quads[:,1].view('i4'),quads[:,2].view('i4'),quads[:,0].view('i4')))
    change=np.any(quads[order[1:],:3]!=quads[order[:-1],:3],axis=1)
    layers=quads[order,3]>>12
    change|=layers[1:]!=layers[:-1]
    starts=np.r_[0,1+np.flatnonzero(change),len(order)]
    pages=[]
    rows=[]
    size=0
    for first,last in zip(starts[:-1],starts[1:]):
        ids=order[first:last]
        x,y,z,layer=map(int,quads[ids[0],:4].view('i4'))
        layer>>=12
        # Stable section ordering preserves model face order for each block.
        vertices=quads[ids,4:]
        width=2 if len(ids)*4<=65536 else 4
        indices=(4*np.arange(len(ids),dtype='u4')[:,None]+np.array([0,1,2,2,3,0],'u4')).astype('<u'+str(width))
        rows.append((packed_origin(x,y,z),layer,indices.size,width,vertices.tobytes(),indices.tobytes()))
        size+=vertices.nbytes+indices.nbytes
        if size>=70_000_000 or last==len(order):
            path=root/f'page-{len(pages):03}.pxm'
            write(header.read_bytes(),125000,rows,path)
            pages.append(path.name)
            rows=[]
            size=0
    (root/'pages.json').write_text(json.dumps(pages))
    return len(quads),len(pages)


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--seed',type=int,default=123456789)
    p.add_argument('--radius-blocks',type=float,help='horizontal draw prefix within the supplied generation domain')
    p.add_argument('--viewport',type=int,nargs=2,default=(960,540),metavar=('WIDTH','HEIGHT'))
    p.add_argument('--unfiltered',action='store_true',help='emit all model faces without screen or foreground rejection for the loss control')
    p.add_argument('--parallel-decoration',action='store_true',help='evaluate the ordered vegetation dependencies in parallel until no read changes')
    p.add_argument('--sample-bounds',action='store_true',help='test occupied columns against separate conservative opaque depths for each sample')
    p.add_argument('--solid-bounds',action='store_true',help='include interior opaque column volumes in conservative section rejection')
    p.add_argument('--dump-columns',action='store_true',help='also save the new terrain and decoration buffers for offline diagnosis')
    p.add_argument('--horizon',type=Path,help='outer camera and resource inputs, excluding any historical depth planes')
    p.add_argument('--horizon-kernels',type=Path,help=argparse.SUPPRESS)
    p.add_argument('--samples',type=Path,help=argparse.SUPPRESS)
    p.add_argument('--dense-horizon',action='store_true',help='run the unpruned column solver for the same polar representation')
    p.add_argument('--draw-stream',type=Path,help='emit a GPU-ordered native draw table and vertex stream using only this live water input')
    p.add_argument('--ray-atlas',type=Path,help='enable world-space queries using a captured base RGBA atlas')
    p.add_argument('--ray-only',action='store_true',help='stop after tracing, before any raster mesh or visibility work')
    p.add_argument('--ray-context',action='store_true',help='allow ray queries inside the freshly generated native footprint')
    p.add_argument('--ray-queries',type=Path,help='optional binary FarRay records for the current seed')
    p.add_argument('--near',type=Path,default=here)
    world=p.add_mutually_exclusive_group()
    world.add_argument('--sector-inner-blocks',type=float,help='generate the ordered benchmark domain from the camera, keeping a full disk inside this radius')
    world.add_argument('--camera-chunks',type=Path,help='fixed benchmark world coordinates for an independent vanilla comparison')
    world.add_argument('--world-radius-blocks',type=float,help='generate a new frustum domain once, keeping draw distance separate')
    for field in ('graph','assets','view','native-footprint','header','output'):
        p.add_argument('--'+field,type=Path,required=True)
    run(p.parse_args())
