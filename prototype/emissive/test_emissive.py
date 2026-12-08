import math
from pathlib import Path
import struct
from tempfile import TemporaryDirectory
import unittest
from PIL import Image
from emissive import source

class EmissionTests(unittest.TestCase):
 def setUp(self):
    self.t=TemporaryDirectory()
    self.addCleanup(self.t.cleanup)
    self.png=Path(self.t.name)/'emissive.png'
 def save(self,px):
    im=Image.new('RGBA',(len(px),1))
    im.putdata(px)
    im.save(self.png)
 def test_fallback_path(self):
    self.assertEqual(source(block_level=0,texture=None).radiance,((0.,0.,0.),))
    self.assertEqual(source(block_level=15,texture=None).radiance,((1.,.7,.38),))
 def test_authored_source_without_vanilla_light(self):
    self.save([(0,255,64,255)])
    self.assertGreater(source(block_level=0,texture=self.png).average_luminance,0.7)
 def test_linear_rgb_alpha_separately(self):
    self.save([(128,0,255,128),(255,255,255,0)])
    m=source(block_level=0,texture=self.png,authored_scale=2.)
    self.assertAlmostEqual(m.radiance[0][0],.2158605001*128/255*2)
    self.assertAlmostEqual(m.radiance[0][2],128/255*2)
    self.assertEqual(m.radiance[1],(0.,0.,0.))
 def test_explicit_black_overrides_fallback(self):
    self.save([(0,0,0,255)])
    self.assertEqual(source(block_level=15,texture=self.png).average_luminance,0.)
 def test_lit_state_gate(self):
    self.save([(255,0,0,255)])
    self.assertEqual(source(block_level=13,texture=self.png,state_enabled=False).average_luminance,0.)
 def test_authored_is_not_double_counted(self):
    self.save([(255,0,0,255)])
    self.assertEqual(source(block_level=15,texture=self.png),source(block_level=0,texture=self.png))
 def test_binary_layout(self):
    self.save([(0,255,0,255),(0,0,255,255)])
    self.assertEqual(struct.unpack('<8f',source(block_level=15,texture=self.png).rgba32f()),(0.,1.,0.,0.,0.,0.,1.,0.))
 def test_invalid_radiance_rejected(self):
    for n in [-1,16,True,15.0]:
      with self.assertRaises(ValueError):source(block_level=n,texture=None)
    with self.assertRaises(ValueError):source(block_level=0,texture=None,fallback_scale=float('nan'))

if __name__=='__main__':unittest.main()
