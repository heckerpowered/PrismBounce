"""Deterministic area-emitter direct-light witness; samples the exact compiled texels."""
from math import pi
from pathlib import Path
from tempfile import TemporaryDirectory
from PIL import Image
from emissive import source

def diffuse_receiver(m, opaque=False):
    """Receiver is origin, normal +Z, unit Lambertian albedo.
    Camera sees receiver along +Z with half-FOV 35 deg. Patch center is offscreen
    at (3,0,2), size 1x1, facing -Z; blocker is at z=1.
    Direct illumination = integrate Le * cos(src)*cos(dst)/(pi*r^2) dA.
    """
    samples=128
    accum=[0.,0.,0.]
    for j in range(samples):
        for i in range(samples):
            u,v=(i+.5)/samples,(j+.5)/samples
            x,y,z=2.5+u,v-.5,2.
            # Every receiver-emitter ray must cross our finite blocker.
            if opaque and 1.2<x/2<1.8 and -.30<y/2<.30: continue
            index=int(v*m.height)*m.width+int(u*m.width)
            r2=x*x+y*y+z*z
            factor=z*z/(pi*r2*r2*samples*samples)
            for c,e in enumerate(m.radiance[index]): accum[c]+=factor*e
    return tuple(accum)

if __name__=='__main__':
  with TemporaryDirectory() as t:
    p=Path(t)/'patch.png'
    im=Image.new('RGBA',(2,1))
    im.putdata([(255,0,0,255),(0,0,255,0)])
    im.save(p)
    authored=source(block_level=0,texture=p,authored_scale=20)
    bright=diffuse_receiver(authored)
    blocked=diffuse_receiver(authored,opaque=True)
    dark=diffuse_receiver(source(block_level=0,texture=p,state_enabled=False))
    assert bright[0]>.01 and bright[1:]==(0.,0.)
    assert blocked==dark==(0.,0.,0.)
    assert authored.radiance[0][0]==20.
    print(f'offscreen red receiver={bright}; blocked={blocked}; disabled={dark}; source radiance={authored.radiance[0]}')
