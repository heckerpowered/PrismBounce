import struct, unittest,math
from tempfile import TemporaryDirectory
from pathlib import Path
from PIL import Image
from pack_emitters import pack

META=[{'atlas':'fixture:block','sprite':'test:red_patch'}]
def mtl(states=0):
    return struct.pack('<4sIII8I',b'MTL1',1,12,2,2,1,0,1,0xffffffff,states,0,0)+bytes((255,255,255,255,255,255,255,0))
def tri(x, scale):
    return struct.pack('<15fI',x,0,2, x,scale,2, x+scale,0,2, 0.,0., .8,0., 0.,1., 0)
def mesh():
    return struct.pack('<4sIII',b'PBM1',0,2,1)+tri(2.,1.)+tri(5.,2.)
def records(data):
 _,m,t,n,start,_,_,_=struct.unpack_from('<4s7I',data)
 base=8+4*m
 return [struct.unpack_from('<IffI',data,4*(base+4*i)) for i in range(n)],start
class EmitterTests(unittest.TestCase):
 def map(self):
    d=TemporaryDirectory(); self.addCleanup(d.cleanup)
    path=Path(d.name)/'emissive.png'
    return path
 def test_area_weighted_proposal_and_reverse_pdf(self):
    p=self.map(); im=Image.new('RGBA',(2,1)); im.putdata([(255,0,0,255),(0,255,0,255)]); im.save(p)
    b=pack(mesh(),mtl(),META,{('fixture:block','test:red_patch'):{'path':p,'strength':5}})
    rows,start=records(b)
    self.assertEqual(len(rows),2)
    self.assertAlmostEqual(rows[0][1],.2)
    self.assertEqual(rows[1][1],1.)
    self.assertAlmostEqual(rows[0][2],.4)
    self.assertAlmostEqual(rows[1][2],.4)
    self.assertEqual(struct.unpack_from('<2f',b,4*(8+4+8)),tuple(row[2] for row in rows))
    self.assertEqual(struct.unpack_from('<8f',b,start*4),(5.,0.,0.,0.,0.,0.,0.,0.))
 def test_black_and_unknown_do_not_emit(self):
    p=self.map(); Image.new('RGBA',(2,1)).save(p)
    self.assertEqual(records(pack(mesh(),mtl(15),META,{}))[0],[])
    self.assertEqual(records(pack(mesh(),mtl(15),META,{('fixture:block','test:red_patch'):{'path':p}}))[0],[])
 def test_complementary_area_solid_angle_mis_and_visibility(self):
    # Integrate uniform emitter at (3,0,2) outside receiver's 35 degree cone.
    grid=128; area_light=0.; visible_with_blocker=0.
    self.assertGreater(math.atan2(2.5,2.),math.radians(35.))
    for j in range(grid):
      for i in range(grid):
        x,y=2.5+(i+.5)/grid,(j+.5)/grid-.5
        d2=x*x+y*y+4.;cosine=2./math.sqrt(d2)
        pLight=d2/cosine
        pBsdf=cosine/math.pi
        wL=pLight*pLight/(pLight*pLight+pBsdf*pBsdf)
        wB=pBsdf*pBsdf/(pBsdf*pBsdf+pLight*pLight)
        self.assertAlmostEqual(wL+wB,1.)
        e=12*pBsdf/pLight/grid**2
        area_light+=e
        if not (1.2<x/2<1.8 and -.3<y/2<.3):visible_with_blocker+=e
    self.assertAlmostEqual(area_light,0.09287623744,places=8)
    self.assertEqual(visible_with_blocker,0.)
if __name__=='__main__':unittest.main()
