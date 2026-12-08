"""Rotation-only projective reprojection, +Z forward, upper-left image UV."""
import math
from dataclasses import dataclass

IDENTITY=((1.,0.,0.),(0.,1.,0.),(0.,0.,1.))
EPS=1e-7

def dot(a,b):
    return sum(x*y for x,y in zip(a,b))

def transpose(m):
    return tuple(zip(*m))

def product(a,b):
    return tuple(tuple(dot(row,col) for col in transpose(b)) for row in a)

def transform(m,v):
    return tuple(dot(row,v) for row in m)

def yaw(a):
    c,s=math.cos(a),math.sin(a)
    return ((c,0.,s),(0.,1.,0.),(-s,0.,c))

def pitch(a):
    c,s=math.cos(a),math.sin(a)
    return ((1.,0.,0.),(0.,c,-s),(0.,s,c))

def old_from_new(world_from_old, world_from_new):
    return product(transpose(world_from_old),world_from_new)

@dataclass(frozen=True)
class Lens:
    tan_half_x: float
    tan_half_y: float

    def __post_init__(self):
        if not all(math.isfinite(n) and n>0 for n in (self.tan_half_x,self.tan_half_y)):
            raise ValueError("FOV tangents must be finite and positive")

    def ray(self,uv):
        return ((2*uv[0]-1)*self.tan_half_x,(1-2*uv[1])*self.tan_half_y,1.)

    def project(self,ray):
        x,y,z=ray
        if z<=EPS:
            return None
        return ((x/z/self.tan_half_x+1)*.5,(1-y/z/self.tan_half_y)*.5)

    def scaled(self,k):
        return Lens(k*self.tan_half_x,k*self.tan_half_y)

def source_uv(output_uv, old_from_new_rotation, output_lens, source_lens):
    return source_lens.project(transform(old_from_new_rotation,output_lens.ray(output_uv)))

def valid_uv(uv):
    return uv is not None and all(0<=x<=1 for x in uv)

def required_source_lens(old_from_new_rotation,output_lens):
    rays=[transform(old_from_new_rotation,output_lens.ray((x,y))) for x in (0,1) for y in (0,1)]
    if min(z for x,y,z in rays)<=EPS:
        return None
    return Lens(max(abs(x/z) for x,y,z in rays),max(abs(y/z) for x,y,z in rays))

def covers_output(old_from_new_rotation,output_lens,source_lens):
    lens=required_source_lens(old_from_new_rotation,output_lens)
    return lens is not None and lens.tan_half_x<=source_lens.tan_half_x and lens.tan_half_y<=source_lens.tan_half_y
