"""Specialize constant-scale volume calls in the exported 26.3 corner graph."""
import re
import struct


# Layer ID, smearing flag, XZ and Y scale, then their optional divisors.
# Each Wide value retains the two float words produced by compile_graph.py.
LAYER=struct.Struct('<2i8f')


def lattice_program(graph, output):
    """Write source and per-layer parameters. The seed stays on the device.

    The coordinate convention is fixed by compile_graph.py. Unsupported
    calls stay in the scalar evaluator. This includes point queries, folded
    coordinates, varying noise frequency and non-unit amplitudes.
    """
    source=(graph/'surface.metal').read_text()
    body=source.partition('struct CornerEval {')[2].partition('\n};')[0]
    if 'thread const float* col;' not in body:
        return
    plan=bytearray()
    offsets={}

    def refs(name):
        arrays=source.partition(' '+name+'[]={')[2].partition('};')[0]
        return [(int(a),int(b)) for a,b in re.findall(r'\{(\d+),(\d+)\}',arrays)]

    def append(ref, scales, smear=False, divisors=()):
        key=(ref,scales,smear,divisors)
        if key in offsets:
            return offsets[key]
        first,count=ref
        offset=len(plan)//LAYER.size
        offsets[key]=offset
        values=[float.fromhex(value[:-1]) for value in scales+divisors]
        if not divisors:
            values.extend([0.]*4)
        for layer in range(first,first+count):
            plan.extend(LAYER.pack(layer,int(smear),*values))
        return offset

    # Preserve both words of the coordinates, the operator order of the
    # scale division and the outer blend. Only replace the octave sums.
    wide=r'\(Wide\(([-+0-9a-fx.p]+f),([-+0-9a-fx.p]+f)\)\)'
    limits=re.search(r'const Wide xzm = '+wide+', ym = '+wide+';',body)
    main=re.search(r'const Wide mxz = xzm / '+wide+', my = ym / '+wide+';',body)
    if limits and main and 'constant const BlendedRef& b = blends[0];' in body:
        for kind,ref in zip(('min_limit','max_limit','main'),refs('blends')):
            name='b.'+kind
            factors='mxz, my' if kind=='main' else 'xzm, ym'
            call=f'stack_add_volume(0.0f, T.layers + {name}.first, {name}.count, T.octaves, true, x, y, z, {factors}, 1.0f)'
            if call in body:
                offset=append(ref,limits.groups(),smear=True,divisors=main.groups() if kind=='main' else ())
                body=body.replace(call,f'lattice.sum(T,{name},{offset})')

    stacks=refs('stacks')
    pattern=r'(constant const StackRef2& s = stacks\[(\d+)\];\s*float v = )stack_add_volume\(0\.0f, T\.layers \+ s\.first, s\.count, T\.octaves, false, x, y, z, '+wide+', '+wide+r', 1\.0f\);'

    def bind(match):
        prefix,stack,*scale=match.groups()
        if int(stack)>=len(stacks):
            return match.group()
        offset=append(stacks[int(stack)],tuple(scale))
        return prefix+f'lattice.sum(T,s,{offset});'

    body=re.sub(pattern,bind,body)
    if not plan:
        return
    body=body.replace('thread const float* col;','thread const float* col;\n    LatticeSample lattice;')
    (output/'region_corner.metal').write_text('struct LatticeCorner {'+body+'\n};\n')
    (output/'axis-plan.bin').write_bytes(plan)
