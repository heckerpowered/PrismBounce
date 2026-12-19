"""CPU operator fixtures; verifies maths but not GPU parity."""
import math
def gain(value,field,blur,contrast=.8,detail=1,blend=.6):
    log=math.log2(max(value,2**-8))
    base=(field[0]/field[1] if field[1]>=.001 else blur)*(1-blend)+blur*blend
    return 2**((contrast-1)*(base-math.log2(.18))+(detail-1)*(log-base))
def bins(values):
    buckets=[[0,0] for _ in range(32)]
    for v in values:
        log=math.log2(max(v,2**-8))
        x=(log+8)/12
        s=min(1.,max(0.,x))*31
        c=math.floor(s)
        for j in range(c,min(31,c+1)+1):
            w=max(0,1-abs(s-j))
            buckets[j][0]+=int(x*w*512)
            buckets[j][1]+=int(w*512)
    return [((a*12-b*8)/512.,b/512.) for a,b in buckets]
def select(value,tiles):
    x=(math.log2(max(value,2**-8))+8)/12
    s=min(1.,max(0.,x))*31
    lo=math.floor(s); t=s-lo
    return [a*(1-t)+b*t for a,b in zip(tiles[lo],tiles[min(31,lo+1)])]
for source in [0.,2**-12,.01,.18,1.,2.,10.,100.,65000.]:
    grid=bins([source]*4096); l=math.log2(max(source,2**-8)); selected=select(source,grid)
    local=gain(source,selected,l); final=source*local
    assert math.isfinite(final) and 0<=final<=65504
    assert abs(local-2**(-.2*(l-math.log2(.18))))/local < .003
    assert gain(source,selected,l,contrast=1.)==1.
    print(f'constant={source:g}; local_gain={local:.8g}; final={final:.8g}')
# Two surfaces sampled at edge, separate bins with exact selection; blurred luminance may cross the edge.
light,dark=12.,.03
grid=bins([light]*2048+[dark]*2048)
blur=math.log2((light+dark)/2)
shadow=gain(dark,select(dark,grid),blur)
lit=gain(light,select(light,grid),blur)
assert math.isfinite(shadow) and math.isfinite(lit) and shadow>lit
# Only the blur term crosses branches. Detail=1 removes contrast-dependent isolated pixel gain.
for x in (.03,12.):
    assert abs(select(x,grid)[0]/select(x,grid)[1]-math.log2(x))<.05
print(f'edge shadow gain={shadow:.8g}, bright gain={lit:.8g}; common blur crosses edge, range-selected base retained')
# Neutral controls bypass statistics in the actual shader; common scalar preserves RGB chromaticity.
rgb=(16.,2.,.5); mean=sum(rgb)/3
s=math.log2(mean); g=gain(mean,select(mean,bins([mean]*4096)),s)
assert abs((rgb[0]*g)/(rgb[1]*g)-8)<1e-12
assert min(g*c for c in rgb)>0 and max(g*c for c in rgb)>1

# Flat Bloom kernels use local_size_x=128; the exposure image kernels use 8x8.
from pathlib import Path
root=Path(__file__).resolve().parents[1]
source=(root/'src/NativeBloom.java').read_text()
planner=source.split('private void localExposure(){',1)[1].split('private void standard(){',1)[0]
assert 'addFlat(' not in planner
assert planner.count('tiles(')==10
for name in ('meter','blur_setup','blur','apply'):
    assert 'local_size_x=8,local_size_y=8' in (root/f'resources/bloom/local_{name}.comp').read_text()
