import json
from pathlib import Path
import struct
import tempfile
import unittest

from native_materials import pack, sprites

def material(layer):
    return dict(atlas="main",sprite="example:bamboo",layer=layer,tint_argb=0xffbbaa99,state_emission=1,quad_emission=0)

class Tests(unittest.TestCase):
    def test_first_frame_and_alpha(self):
        with tempfile.TemporaryDirectory() as d:
            root=Path(d)
            rgba=bytes(range(16))
            (root/"raw").write_bytes(rgba)
            p=root/"capture.json"
            p.write_text(json.dumps(dict(sprites=[dict(atlas="main",id="example:bamboo",width=2,height=2,frameWidth=1,frameHeight=2,rgbaFile="raw")])))
            a=sprites([p])
            self.assertEqual(a[("main","example:bamboo")],(1,2,rgba[:4]+rgba[8:12]))
            b=pack([material("CUTOUT"),material("TRANSLUCENT")],a)
            self.assertEqual(struct.unpack_from("<4sIII",b),(b"MTL1",2,20,2))
            self.assertEqual(struct.unpack_from("<8I",b,16),(1,2,0,1,0xffbbaa99,1,0,0))
            self.assertEqual(struct.unpack_from("<8I",b,48),(1,2,0,2,0xffbbaa99,1,0,0))
            self.assertEqual(b[80:],rgba[:4]+rgba[8:12])

    def test_shared_root_and_escape(self):
        with tempfile.TemporaryDirectory() as d:
            root=Path(d)
            section=root/"chunk";section.mkdir()
            (root/"shared.rgba").write_bytes(bytes([1,2,3,255]))
            p=section/"capture.json"
            p.write_text(json.dumps(dict(sprites=[dict(atlas="main",id="example:bamboo",width=1,height=1,frameWidth=1,frameHeight=1,rgbaFile="../shared.rgba")])))
            with self.assertRaises(ValueError):
                sprites([p])
            self.assertEqual(sprites([p],root)[("main","example:bamboo")],(1,1,bytes([1,2,3,255])))

    def test_missing_sprite_is_not_flat_color(self):
        with self.assertRaises(ValueError):
            pack([material("SOLID")],{})

if __name__=="__main__":
    unittest.main()
