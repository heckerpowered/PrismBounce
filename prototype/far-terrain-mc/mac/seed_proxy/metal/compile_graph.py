"""Lower the stock 26.3 router and immutable noise recipes to Metal. No world seed is read here."""
import argparse, hashlib, json, math, re, struct, sys
from pathlib import Path
p=argparse.ArgumentParser()
for arg in ('upstream','router','ir','out'):p.add_argument(arg,type=Path)
a=p.parse_args()
a.out.mkdir(exist_ok=True,parents=True)
here=Path(__file__).resolve().parent
ir=json.loads(a.ir.read_text())
router=a.router.read_text()
if ir['minecraft']!='26.3' or 'kChannelNodeIds[kNumChannels] = {194, 199, 207, 210, 214}' not in router:
    raise ValueError('Expected the stock 26.3 Overworld router')
# Standalone getNoiseBiome uses Climate.Sampler.sampleValue at a quart.
# The full-chunk climate graph uses sampleVolume with different noise arithmetic.
sys.path.insert(0,str(a.upstream/'cuda/codegen'))
from gen_router import Ctx,Gen
from ir import IR
graph_ir=IR(str(a.ir))
climate_gen=Gen(graph_ir,json.loads(a.ir.with_name('overworld_terrain.json').read_text()))
for ctx,roots in [(Ctx('ClimateColumns','pt','ident_y0','err'),[graph_ir.nodes[node]['in'] for node in climate_gen.col_b]),(Ctx('ClimateAtSurface','pt','col','err',col_nodes=climate_gen.col_b),climate_gen.climate_roots)]:
    router+='\n'+'\n'.join(climate_gen.emit_struct(ctx,roots))
def f32(x):return struct.unpack('f',struct.pack('f',x))[0]
def f64hex(x):return struct.unpack('>d',bytes.fromhex(x[2:]))[0]
def pair(x):return f32(x),f32(x-f32(x))
def wide(x):
    h,l=pair(x)
    return f'Wide({h.hex()}f,{l.hex()}f)'
def digest(name):return struct.unpack('>QQ',hashlib.md5(name.encode()).digest())
keys=re.findall('"([^"]+)"',re.search(r'kNoiseKeys\[kNumNoises\].*?;',router)[0])
layers=[];smears=[];recipes=[];stacks=[]
def layer(frequency,amplitude,smear=0.):
    layers.append(struct.pack('<fffi',*pair(frequency),amplitude,len(layers)))
    smears.append(struct.pack('<ff',*pair(smear)))
for key in keys:
    d=ir['noises'][key];n=d['octave_count'];b=d['base_octave']
    amp=f64hex(d['base_amplitude'])
    factors=list(map(f64hex,d['amplitude_modifiers'])) or [1.]*n
    base=amp*((2**(n-1))/(2**n-1)) if d['normalize']!='disabled' else amp
    octs=[(b+i,base*2**(-i)*v) for i,v in enumerate(factors) if v]
    var=sum((.2702247831245211*abs(v))**2 for _,v in octs)
    norm=math.fsum(abs(v) for _,v in octs)*.3333333333333333/(math.sqrt(var)*math.sqrt(2)) if var else 0
    if d['normalize']=='legacy' and norm:
        norm=amp*.5*.3333333333333333/(.1*(1+1/(octs[-1][0]-octs[0][0]+1)))
    start=len(layers)
    for octave,amplitude in octs:
        for second in (0,1):
            recipes.append(struct.pack('<QQQQiiii',*digest(key),*digest(f'octave_{octave}'),len(layers),1,second,0))
            layer(2.**octave*(1.0181268882175227 if second else 1.),norm*amplitude)
    stacks.append((start,len(layers)-start))
blend=ir['nodes'][60];bs=684.412*f64hex(blend['y_scale'])*f64hex(blend['smear_scale_multiplier'])
recipes.append(struct.pack('<QQQQiiii',*digest('minecraft:terrain'),0,0,len(layers),40,-1,0))
blend_stacks=[]
for n,s,factor in [(16,bs,f32(.99998474)),(16,bs,f32(.99998474)),(8,bs/f64hex(blend['y_factor']),12.75)]:
    blend_stacks.append((len(layers),n))
    for j in range(n):layer(2.**(-j),factor/(2**n-1)*2**j,s*2.**(-j))
for name,rows in [('recipes',recipes),('layers',layers),('smears',smears)]:
    (a.out/(name+'.bin')).write_bytes(b''.join(rows))
def refs(pairs):return ','.join('{%d,%d}'%v for v in pairs)
types='struct StackRef2{int first,count;};struct BlendedRef{StackRef2 min_limit,max_limit,main;};'
types+='constant StackRef2 stacks[]={'+refs(stacks)+'}; constant BlendedRef blends[]={{'+refs(blend_stacks)+'}};'
types+='struct RouterTables{device const PerlinOctave* octaves;device const StackLayer* layers;};'
def splines():
    nodes=[];entries=[];wrappers=[];seen={}
    def table(s,coords):
        token=json.dumps([s,coords],sort_keys=True)
        if token in seen:return seen[token]
        if 'k' in s:return -1,s['k'],0
        children=[table(k,coords) for k in s['val']]
        off=len(entries);entries.extend((x,d,c[0],c[1]) for x,d,c in zip(s['loc'],s['der'],children))
        idx=len(nodes);nodes.append((coords.index(s['coord']),off,len(children)))
        seen[token]=idx,0,1+max(c[2] for c in children)
        return seen[token]
    for rid,coords in [(32,[17,20,31]),(39,[17,20,31,23]),(51,[17,20,23,31])]:
        i,_,depth=table(ir['nodes'][rid]['spline'],coords)
        wrappers.append(f'inline float spline_{rid}(thread const float* x){{return eval_spline<{depth}>({i},0,x);}}')
    rows=lambda items:','.join('{'+','.join(map(str,row))+'}' for row in items)
    return ('struct Knot{uint loc,d;int child;uint k;};struct Spline{int axis,off,n;};constant Spline splines[]={'+rows(nodes)+'};constant Knot points[]={'+rows(entries)+'};\n'+(here/'spline.metal').read_text()+'\n'+'\n'.join(wrappers))
inc=a.upstream/'cpu/include/mccuda'
java=(inc/'javamath.h').read_text()
java=java[java.index('// Java int arithmetic'):java.index('// java.lang.Math.min')]+java[java.index('// java.lang.Math.min'):java.index('MCC_HD MCC_FI double java_dmin')]+java[java.index('MCC_HD MCC_FI int32_t java_imin'):java.index('}  // namespace mcc')]
df=(inc/'df_ops.h').read_text().split('namespace mcc {')[1].split('// ---- InterpolatedFunction')[0]
noise=(inc/'noise_eval.h').read_text().split('namespace mcc {')[1].split('}  // namespace mcc')[0]
noise=noise[:noise.index('// GradientNoise.GRADIENT')]+noise[noise.index('MCC_HD MCC_FI int grad_c'):noise.index('constexpr double kHalfRoundOff')]+noise[noise.index('MCC_HD MCC_FI int perm_at'):]
noise=noise[:noise.index('// ---- tabulated coordinate')]+noise[noise.index('// NoiseStack.get(x, y, z)'):]
noise=re.sub(r'const (PerlinOctave|StackLayer)([&*])',r'device const \1\2',noise)
def graph(name):
    body=router.split('struct '+name+' {',1)[1].split('\n};',1)[0]
    body=body.split('    MCC_HD void dump')[0]
    return 'struct '+name+' {'+body+'\n};'
core=java+df+noise+types+splines()+''.join(graph(name) for name in ('ColumnA','CornerEval','ClimateColumns','ClimateAtSurface','VolY0Eval','PointY0','PointEval'))
point_functions=router[router.index('MCC_GEN_FN float fts_find'):].split('}  // namespace',1)[0]
core+='constant int kFtsLowerBound=-64,kFtsCellHeight=8;\n'+point_functions
core=core.replace('std::sqrt(static_cast<double>(x))','sqrt(x)').replace('mcc::','').replace('MCC_HD MCC_FI','inline').replace('MCC_GEN_FN','inline')
core=core.replace('PointY0* sub','thread PointY0* sub').replace('PointY0& sub','thread PointY0& sub')
core=core.replace('const VolumeCorners&','thread const VolumeCorners&')
core=core.replace('const GradientPlan&','thread const GradientPlan&').replace('const RouterTables&','thread const RouterTables&')
core=core.replace('const StackRef2&','constant const StackRef2&').replace('const BlendedRef&','constant const BlendedRef&')
core=core.replace('T.stacks','stacks').replace('T.blended','blends')
core=core.replace('const float* col','thread const float* col')
core=re.sub(r'(?:const )?double\b',lambda m:m.group().replace('double','Wide'),core)
core=re.sub(r'0x[0-9a-fA-F]+\.[0-9a-fA-F]+p[+-]\d+(?![\df])\b',lambda m:wide(float.fromhex(m[0])),core)
core=core.replace('originalY >= 0.0','originalY >= Wide(0.f)')
core=core.replace('uint8_t','uchar').replace('static_cast<Wide>(1.0E-7f)','Wide(1.0E-7f)')
core=core.replace('std::','')
(a.out/'surface.metal').write_text((here/'wide.metal').read_text()+core+(here/'seed.metal').read_text()+(here/'surface.metal').read_text()+'\n'+('constant ulong AQ_KEY0=%dul,AQ_KEY1=%dul;\n'%digest('minecraft:aquifer'))+(here/'aquifer.metal').read_text()+(here/'biome.metal').read_text()+(here/'grid.metal').read_text())
