from pathlib import Path
import numpy as np
import sys
base,candidate=map(Path,sys.argv[1:])
for fn in ("src/RrDisplay.java","src/BloomSettings.java","src/BloomOptions.java","resources/bloom/bloom_resize.comp"):
    assert (base/fn).read_bytes()==(candidate/fn).read_bytes()
def standard(infile):
    return infile.read_text(encoding="utf-8").split("private void standard()",1)[1].split("private void convolution",1)[0]
assert standard(base/"src/NativeBloom.java")==standard(candidate/"src/NativeBloom.java")
R=30
for n,w,h in [(1024,640,480),(1024,960,540),(1024,540,960),(2048,1920,1080),(2048,1988,900)]:
    y,x=np.ogrid[-R:R+1,-R:R+1]
    rad=np.hypot(x,y)
    a=rad*45/(h*.5)
    q=a+.02
    k=(.384*2.61e6*np.exp(-(a/.02)**2)+.478*20.91/q**3+.138*72.37/q**2)*(rad<=R)
    k/=k.sum()
    assert np.max(np.abs(k-k.T))<1e-15
    assert np.all(np.diff(k[R,R:])<0)
    assert abs(k.sum()-1)<1.e-14
    assert k[R,2*R]>0
    frame=np.zeros((n,n))
    ids=np.arange(-R,R+1)%n
    frame[np.ix_(ids,ids)]=k
    spectrum=np.fft.fft2(frame)
    assert abs(spectrum[0,0]-1)<1e-12 and np.max(abs(spectrum.imag))<1e-14
    prefix=np.pad(k.cumsum(0).cumsum(1),((1,0),(1,0)))
    yy,xx=np.ogrid[:h,:w]
    lx=np.maximum(R+xx-(w-1),0); ux=np.minimum(R+xx,2*R)+1
    ly=np.maximum(R+yy-(h-1),0); uy=np.minimum(R+yy,2*R)+1
    admitted=prefix[uy,ux]-prefix[ly,ux]-prefix[uy,lx]+prefix[ly,lx]
    def conv(signal):
        frame.fill(0)
        frame[:h,:w]=signal
        cropped=np.fft.ifft2(np.fft.fft2(frame)*spectrum).real[:h,:w]
        return cropped+signal*(1-admitted)
    # Unequal HDR values across color lanes verify no threshold, compression or tint.
    for value in (.01,4.,42000.):
        constant=np.full((h,w),value)
        assert np.max(abs(conv(constant)-constant))<1e-9
    for py,px in [(0,0),(0,w//2),(h//2,w//2),(h-1,w-1)]:
        impulse=np.zeros((h,w));impulse[py,px]=12.
        actual=conv(impulse)
        assert np.isfinite(actual).all()
        assert abs(actual.sum()-12.)<1e-10 and actual.min()>-1e-12
        if px<=R: assert abs(actual[py,-1])<1e-12
        if py<=R: assert abs(actual[-1,px])<1e-12
        assert abs(actual[py,px]-12*(k[R,R]+(1-admitted[py,px])))<1e-12
    print(f'FOG_GLOW_PRESET_REFERENCE {w}x{h} DC=all-pixels energy=center+edge+corner no-wrap')
