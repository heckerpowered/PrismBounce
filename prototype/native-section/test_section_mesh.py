import json
from pathlib import Path
import struct
import tempfile
import unittest

from section_mesh import Node, bvh, section_triangles, write_scene

def fixture():
    verts = [{"x": x, "y": y, "z": z, "u": u, "v": v, "nativeLight": 14, "nativeColorArgb": 0}
             for x,y,z,u,v in ((0,0,0,.2,.5),(1,0,0,.4,.5),(1,1,0,.4,.75),(0,1,0,.2,.75))]
    return {"schema":1, "sectionOrigin":[64,32,-16], "draws":[
        {"kind":"block", "layer":"CUTOUT", "blockId":"example:unknown_mod_block",
         "vertexCount":4, "atlas":"minecraft:blocks", "sprite":"example:shape",
         "spriteRect":[.2,.5,.4,.75], "tintArgb":0xffaa9988, "materialFlags":7,
         "stateEmission":0, "authoredQuadEmission":3, "vertices":verts}]}

class Tests(unittest.TestCase):
    def test_world_positions_and_uv(self):
        a, b = section_triangles(fixture())
        self.assertEqual(a.positions, ((64,32,-16),(65,32,-16),(65,33,-16)))
        self.assertEqual(a.uv, ((0,0),(1,0),(1,1)))
        self.assertEqual(b.uv, ((0,0),(1,1),(0,1)))
        self.assertEqual(a.surface.layer, "CUTOUT")
        self.assertEqual(a.surface.tint_argb, 0xffaa9988)
        self.assertEqual(a.surface.quad_emission, 3)
        self.assertEqual(a.surface.state_emission, 0)
        self.assertFalse(hasattr(a.surface, "nativeLight"))

    def test_overhang_preserved_without_voxel_clipping(self):
        a = fixture()
        a["draws"][0]["vertices"][0]["x"] = -.03
        tris = list(section_triangles(a))
        nodes, ordered = bvh(tris, 1)
        self.assertAlmostEqual(nodes[0].lower[0], 63.97)
        self.assertEqual(nodes[0].left, 1)
        self.assertEqual(nodes[0].right, 2)
        self.assertEqual([n.count for n in nodes], [0,1,1])
        self.assertCountEqual(ordered, tris)

    def test_raw_atlas_uv_when_no_sprite(self):
        a = fixture()
        a["draws"][0]["sprite"] = None
        tri = next(section_triangles(a))
        self.assertEqual(tri.uv[0], (.2,.5))

    def test_reject_truncated_capture(self):
        a = fixture()
        a["draws"][0]["vertices"].pop()
        with self.assertRaises(ValueError):
            list(section_triangles(a))

    def test_empty_and_header(self):
        self.assertEqual(bvh([]), ([],[]))
        with tempfile.TemporaryDirectory() as root:
            p = Path(root)
            src=p/"capture.json"; dst=p/"mesh.bin"
            src.write_text(json.dumps(fixture()))
            materials=write_scene([src], dst)
            self.assertEqual(len(materials),1)
            payload=dst.read_bytes()
            self.assertEqual(struct.unpack_from("<4sIII",payload),(b"PBM1",1,2,1))
            self.assertEqual(len(payload),16+40+64*2)

if __name__=="__main__":
    unittest.main()
