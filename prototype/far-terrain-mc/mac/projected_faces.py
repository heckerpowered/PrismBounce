"""Bake a fixed-view terrain proxy from native opaque/cutout primitive-ID feedback.

The feedback format is raw bottom-up RGBA8. RGB is a little-endian, one-based
source quad index across the archive. Alpha 172/173 identifies the first/second
triangle in that quad. All other alpha values are ignored. Never omit a required
sample phase. Translucent surfaces keep every source quad for sorting and blending.
"""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import struct
import tempfile
import zlib
from zipfile import ZipFile, ZIP_DEFLATED

import numpy as np

RANGE = struct.Struct('>qBiBii')
VERTEX = np.dtype([('pos','<f4',3),('colour','<u4'),('uv','<f4',2),('light','<u4')])
SAMPLE_SUFFIXES = [''] + [f'-s{i}' for i in range(16)]


def origin(packed):
    return (packed >> 38, ((packed & 4095) ^ 2048) - 2048, (((packed >> 12) & 0x3ffffff) ^ 0x2000000) - 0x2000000)


def load_quads(path):
    data = memoryview(zlib.decompress(path.read_bytes()))
    if data[:4] != b'PXM1':
        raise ValueError('Expected a native PXM1 archive')
    header = 6 + struct.unpack_from('>H', data, 4)[0]
    distance, count = struct.unpack_from('>ii', data, header)
    table = header + 8
    end = table + count * RANGE.size
    start = end + 4
    index = start + struct.unpack_from('>I', data, end)[0] + 4
    if index > len(data) or index + struct.unpack_from('>I', data, index - 4)[0] != len(data):
        raise ValueError('Invalid PXM1 buffer lengths')
    rows = []
    for k, layer, n, width, vertex, offset in RANGE.iter_unpack(data[table:end]):
        if layer not in (0,1,2) or n <= 0 or n % 6 or width not in (0,2,4):
            raise ValueError('Invalid source range')
        if layer != 2 and width:
            raise ValueError('Feedback requires the native sequential quad indices in opaque layers')
        vertex_bytes = n//6*4*VERTEX.itemsize
        if vertex < 0 or vertex+vertex_bytes > index-4-start or offset < 0 or offset+n*width > len(data)-index:
            raise ValueError('Source range outside native geometry buffers')
        faces = np.frombuffer(data, dtype=VERTEX, count=n//6*4, offset=start+vertex).reshape(-1,4)
        rows.append((k, layer, faces, data[index+offset:index+offset+n*width], width))
    return bytes(data[:header]), distance, rows


def write_archive(path, parts):
    if path.exists():
        raise FileExistsError(path)
    with tempfile.TemporaryDirectory(dir=path.parent) as work:
        staged = Path(work) / 'scene'
        with staged.open('wb') as out:
            compressor = zlib.compressobj(4)
            for part in parts:
                out.write(compressor.compress(part))
            out.write(compressor.flush())
        os.link(staged, path)


def archive_digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').digest()


def edit_shader(source, marker, replacement):
    if source.count(marker) != 1:
        raise ValueError('Unsupported 26.3 terrain shader at ' + marker)
    return source.replace(marker, replacement)


def feedback_pack(client, destination):
    root = 'assets/minecraft/shaders/'
    names = ('core/terrain.vsh','core/terrain.fsh','include/texture_sampling.glsl')
    digest = hashlib.sha256()
    with ZipFile(client) as jar, ZipFile(destination, 'x', ZIP_DEFLATED) as out:
        out.writestr('pack.mcmeta', json.dumps({'pack': {'description':'Prism native triangle feedback','min_format':[97,0],'max_format':[97,1]}}))
        for name in names:
            source = jar.read(root+name).decode()
            if name.endswith('.vsh'):
                source = edit_shader(source, 'void main()', 'layout(location = 5) flat out vec4 feedback;\nvoid main()')
                source = edit_shader(source, '    gl_Position', '    feedback=ChunkVisibility<0.0 ? vec4(Color.rgb,173./255.) : vec4(0.);\n    gl_Position')
                source = edit_shader(source, '1.0, ChunkVisibility,', '1.0, abs(ChunkVisibility),')
            elif name.endswith('.fsh'):
                source = edit_shader(source, 'void main()', 'layout(location = 5) flat in vec4 feedback;\nvoid main()')
                source = edit_shader(source, 'fragColor = calculateFinalColor(color);', 'fragColor = vec4(feedback.rgb,feedback.a>0. ? (172.+float(gl_PrimitiveID & 1))/255. : 0.);')
            data = source.encode()
            out.writestr(root+name, data)
            digest.update(hashlib.sha256(data).digest())
    return digest.digest()


def page_digest(paths):
    if len(paths) == 1:
        return archive_digest(paths[0])
    digest = hashlib.sha256()
    for path in paths:
        digest.update(archive_digest(path))
    return digest.digest()


def load_pages(paths):
    head, distance, rows = load_quads(paths[0])
    seen = {(key, layer) for key, layer, *_ in rows}
    for path in paths[1:]:
        other_head, other_distance, extra = load_quads(path)
        if (other_head, other_distance) != (head, distance):
            raise ValueError(f'Incompatible native page {path}')
        for key, layer, *_ in extra:
            if (key, layer) in seen:
                raise ValueError(f'Duplicate draw range in {path}')
            seen.add((key, layer))
        rows.extend(extra)
    return head, distance, rows


def tag(args):
    paths = [args.archive, *args.additional_page]
    outputs = [args.output] + [args.output.with_name(f'{args.output.stem}-{i}{args.output.suffix}') for i in range(1, len(paths))]
    targets = [*outputs, args.pack]
    if len({path.resolve() for path in targets}) != len(targets) or any(path.exists() for path in targets):
        raise ValueError('Select distinct new output paths')
    source = page_digest(paths)
    next_id = 1
    configuration = None
    published = []
    with tempfile.TemporaryDirectory(dir=args.pack.parent) as work:
        staged_pack = Path(work) / 'feedback.zip'
        digest = feedback_pack(args.client, staged_pack)
        try:
            for path, output in zip(paths, outputs):
                head, dist, rows = load_quads(path)
                if configuration is None:
                    configuration = (head, dist)
                if (head, dist) != configuration:
                    raise ValueError(f'Incompatible native page {path}')
                table, vertices, indices = bytearray(), bytearray(), bytearray()
                for key, layer, quads, index_data, width in rows:
                    n = len(quads)
                    if next_id + n > 1 << 24:
                        raise ValueError('Source pages exceed the RGB24 primitive ID limit')
                    indices.extend(bytes(-len(indices) % 4))
                    table.extend(RANGE.pack(key, layer, n*6, width, len(vertices), len(indices)))
                    if layer != 2:
                        quads = quads.copy()
                        quads['colour'] = (quads['colour'] & 0xff000000) | np.arange(next_id, next_id+n, dtype='<u4')[:, None]
                    vertices.extend(quads.tobytes())
                    indices.extend(index_data)
                    next_id += n
                write_archive(output, [b'PXI1', digest, source, head[4:], struct.pack('>ii', dist, len(rows)), table, struct.pack('>I', len(vertices)), vertices, struct.pack('>I', len(indices)), indices])
                published.append(output)
                del rows, vertices, indices
            os.link(staged_pack, args.pack)
        except BaseException:
            for path in published:
                path.unlink()
            raise


def read_visibility(prefix, total, camera):
    result = np.zeros(total+1, 'u1')
    raster_size = camera['width'] * camera['height']
    for suffix in SAMPLE_SUFFIXES:
        p = Path(str(prefix)+suffix+'-terrain.rgba')
        rgba = np.fromfile(p,'<u4')
        if len(rgba)!=raster_size:
            raise ValueError(f'Unexpected framebuffer size in {p}')
        for tri in (0,1):
            ids = rgba[rgba>>24==172+tri] & 0xffffff
            if ids.size and (ids.max()>total or ids.min()==0):
                raise ValueError(f'Invalid primitive ID in {p}')
            result[np.unique(ids)] |= 1 << tri
    if not result.any():
        raise ValueError('No archive triangles observed in the feedback')
    return result


def triangle_mesh(quads, mask):
    present = mask!=0
    quads, mask = quads[present], mask[present]
    lengths = np.where(mask==3,4,3)
    starts = lengths.cumsum()-lengths
    corners = np.where((mask==2)[:,None], np.array([2,3,0,0]), np.arange(4))
    vertices = np.take_along_axis(quads,corners,axis=1)[np.arange(4)<lengths[:,None]]
    indices = starts[:,None] + np.array([0,1,2,2,3,0])
    indices = indices[np.arange(6)<np.where(mask==3,6,3)[:,None]]
    width = 2 if len(vertices)<=65536 else 4
    return vertices, len(indices), indices.astype('<u'+str(width)).tobytes(), width


def bake(args):
    paths = [args.archive, *args.additional_page]
    head, distance, rows = load_pages(paths)
    camera = json.loads(Path(str(args.feedback)+'-camera.json').read_text())
    keys = ('eye','yaw','pitch','verticalFov','width','height','seed','projectionM22','projectionM32','sourceSha256','rotation','projection')
    for suffix in SAMPLE_SUFFIXES[1:]:
        other = json.loads(Path(str(args.feedback)+suffix+'-camera.json').read_text())
        if any(other[key]!=camera[key] for key in keys):
            raise ValueError('Camera changed during feedback capture')
    if camera['sourceSha256'] != page_digest(paths).hex():
        raise ValueError('The feedback comes from a different native archive')
    config = head[6:].decode('ascii').split('/')
    if int(config[1])!=camera['seed'] or args.minimum < 0 or not math.isfinite(args.minimum):
        raise ValueError('Invalid seed or minimum horizontal distance')
    protected = set(map(tuple,json.loads(args.preserve.read_text()))) if args.preserve else set()
    eye = camera['eye']
    visibility = read_visibility(args.feedback, sum(len(q) for _,_,q,_,_ in rows), camera)
    table, vertices, indices = bytearray(), bytearray(), bytearray()
    depth = None
    if args.transparent_minimum is not None:
        if not math.isfinite(args.transparent_minimum) or args.transparent_minimum < args.minimum:
            raise ValueError('Transparent simplification must start within the selected terrain band')
        from transparent_coverage import read_opaque_depth, visible_quads, filter_translucent
        depth = read_opaque_depth(args.feedback, camera, SAMPLE_SUFFIXES)
    start = 1
    singles = band_input = band_output = 0
    for k, layer, q, ix, width in rows:
        n = len(q)
        mask = visibility[start:start+n]
        start += n
        x,y,z = origin(k)
        in_band = (x+8-eye[0])**2+(z+8-eye[2])**2 >= args.minimum**2
        index_count = n*6
        if in_band:
            band_input += n*2
            if layer!=2 and (x,y,z) not in protected:
                if not mask.any():
                    continue
                singles += int(np.count_nonzero((mask==1)|(mask==2)))
                q,index_count,ix,width = triangle_mesh(q,mask)
            if layer == 2 and depth is not None and (x,y,z) not in protected and (x+8-eye[0])**2+(z+8-eye[2])**2 >= args.transparent_minimum**2:
                keep = visible_quads(q['pos'], x, y, z, *depth)
                if not keep.any():
                    continue
                if not args.whole_transparent_ranges:
                    q,ix,width = filter_translucent(q,ix,width,keep)
                    index_count = len(q)*6
            band_output += index_count//3
        indices.extend(bytes(-len(indices)%4))
        table.extend(RANGE.pack(k,layer,index_count,width,len(vertices),len(indices))+struct.pack('>I',q.size))
        vertices.extend(q.tobytes())
        indices.extend(ix)
    if band_input == 0 or band_output == 0:
        raise ValueError('The selected band has no retained geometry')
    view = struct.pack('>3d3f2i',*eye,camera['yaw'],camera['pitch'],camera['verticalFov'],camera['width'],camera['height'])
    view += struct.pack('>32f', *camera['rotation'], *camera['projection'])
    write_archive(args.output, [b'PXV1',view,b'PXT1\0',head[4:],struct.pack('>ii',distance,len(table)//26),table,struct.pack('>I',len(vertices)),vertices,struct.pack('>I',len(indices)),indices])
    print(json.dumps(dict(input_triangles_in_band=band_input,output_triangles_in_band=band_output,single_triangle_faces=singles)))


def preserve_errors(args):
    """Identify native sections covering samples where the candidate differs."""
    paths = [args.archive, *args.additional_page]
    _, _, rows = load_pages(paths)
    ends = np.cumsum([len(quads) for _, _, quads, _, _ in rows])
    source = page_digest(paths).hex()
    keep = {tuple(pos) for pos in json.loads(args.previous.read_text())} if args.previous else set()
    if args.neighbors < 0:
        raise ValueError('The neighborhood radius is measured in nonnegative section steps')
    origins = {origin(row[0]) for row in rows}
    failing = set()
    unassigned = 0
    for suffix in SAMPLE_SUFFIXES:
        feedback = str(args.feedback) + suffix
        pair = str(args.pair) + suffix
        camera = json.loads(Path(feedback + '-camera.json').read_text())
        other = json.loads(Path(pair + '-camera.json').read_text())
        keys = ('seed', 'width', 'height', 'eye', 'yaw', 'pitch', 'verticalFov', 'projectionM22', 'projectionM32')
        if camera['sourceSha256'] != source or any(camera[k] != other[k] for k in keys):
            raise ValueError('Camera or source mismatch at ' + pair)
        count = camera['width'] * camera['height']
        tagged = np.fromfile(feedback + '-terrain.rgba', '<u4')
        if len(tagged) != count:
            raise ValueError('Incomplete feedback frame at ' + feedback)
        differs = np.zeros(count, dtype=bool)
        for stage in ('OPAQUE', 'TRANSLUCENT'):
            for ext in ('rgba', 'f32'):
                a, b = [np.fromfile(pair+'-'+stage+'-'+kind+'.'+ext, '<u4') for kind in ('original', 'proxy')]
                if len(a) != count or len(b) != count:
                    raise ValueError('Incomplete comparison at ' + pair)
                differs |= a != b
        winners = tagged[differs]
        opaque = (winners >> 24 == 172) | (winners >> 24 == 173)
        unassigned += int(np.count_nonzero(~opaque))
        ids = np.unique(winners[opaque] & 0xffffff)
        if ids.size and (ids[0] == 0 or ids[-1] > ends[-1]):
            raise ValueError('Invalid feedback at ' + feedback)
        failing.update(origin(rows[i][0]) for i in np.searchsorted(ends, ids))
    offsets = range(-args.neighbors * 16, args.neighbors * 16 + 1, 16)
    for x, y, z in failing:
        keep.update((x+dx, y+dy, z+dz) for dx in offsets for dy in offsets for dz in offsets if (x+dx, y+dy, z+dz) in origins)
    with args.output.open('x') as out:
        json.dump(sorted(keep), out)
    print(json.dumps(dict(preserve_sections=len(keep),unassigned_samples=unassigned)))


def certify(args):
    """Compare both terrain passes at the center and the 16 subpixel phases."""
    camera = json.loads(Path(str(args.prefix)+'-camera.json').read_text())
    keys = ('width','height','seed','eye','yaw','pitch','verticalFov','projectionM22','projectionM32')
    pixels = int(camera['width'])*int(camera['height'])
    if pixels <= 0:
        raise ValueError('Invalid framebuffer size')
    result = {}
    for stage in ('OPAQUE','TRANSLUCENT'):
        for ext in ('rgba','f32'):
            changed = 0
            nonempty = False
            for suffix in SAMPLE_SUFFIXES:
                base = str(args.prefix)+suffix
                other = json.loads(Path(base+'-camera.json').read_text())
                if any(other[key]!=camera[key] for key in keys):
                    raise ValueError('Mismatched camera at '+base)
                a, b = [np.fromfile(base+'-'+stage+'-'+kind+'.'+ext,'<u4') for kind in ('original','proxy')]
                if len(a)!=pixels or len(b)!=pixels:
                    raise ValueError('Incomplete terrain readback at '+base)
                changed += int(np.count_nonzero(a!=b))
                nonempty |= bool(np.any(a!=0))
            if not nonempty:
                raise ValueError('Empty reference for '+stage+' '+ext)
            result[stage+'_'+ext] = dict(changed=changed,samples=pixels*len(SAMPLE_SUFFIXES))
    print(json.dumps(result,indent=2))
    return int(any(field['changed'] for field in result.values()))


if __name__ == '__main__':
    p=argparse.ArgumentParser(description=__doc__)
    sub=p.add_subparsers(dest='mode',required=True)
    feedback=sub.add_parser('tag',help='Write an ID archive and its matching 26.3 resource pack')
    for key in ('archive', 'client', 'output', 'pack'):
        feedback.add_argument(key, type=Path)
    build=sub.add_parser('bake',help='Write the view-dependent triangle stream')
    for key in ('archive', 'feedback', 'output'):
        build.add_argument(key, type=Path)
    build.add_argument('--minimum',type=float,required=True,help='Horizontal distance in blocks, measured at section centers')
    build.add_argument('--preserve',type=Path,help='JSON list of section origins that need original shading or geometry')
    refine = sub.add_parser('preserve', help='Restore complete source sections at measured errors before rebaking')
    for key in ('archive', 'feedback', 'pair', 'output'):
        refine.add_argument(key, type=Path)
    refine.add_argument('--neighbors', type=int, default=0, help='Restore this many neighboring section rings around newly observed errors')
    refine.add_argument('--previous', type=Path, help='Add to a previous list of restored sections')
    check=sub.add_parser('certify',help='Require bit-identical paired RGBA8 and D32 terrain pass dumps at all 17 phases')
    check.add_argument('prefix',type=Path)
    for command in (feedback, build, refine):
        command.add_argument('--additional-page', type=Path, action='append', default=[], help='Append a native page in capture order. May be repeated.')
    build.add_argument('--transparent-minimum', type=float, help='Horizontal distance in blocks to begin testing translucent bounds against measured opaque depth')
    build.add_argument('--whole-transparent-ranges', action='store_true', help='Keep the entire transparent section draw if any of its quads might be visible')
    args=p.parse_args()
    raise SystemExit({'tag':tag,'bake':bake,'certify':certify,'preserve':preserve_errors}[args.mode](args))
