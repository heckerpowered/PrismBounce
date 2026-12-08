import math
from pathlib import Path
import struct
import sys
import tempfile
import unittest
from bake_geometry import Assets, ModelBaker, intersect_cpu, TRIANGLE, WORDS_PER_TRIANGLE, cross, sub, dot

JAR=sys.argv.pop(1)
A=Assets(JAR)
def fixture(state):
    b=ModelBaker(A)
    assert b.block(state)=='geometry',state
    return b

def hit(b,p,d,lo=0,hi=99,alpha=True):
    return intersect_cpu(b.tris,b.tiles,p,d,lo,hi,alpha)

class Tests(unittest.TestCase):
    def test_standing_torch_full_geometry_extent(self):
        b=fixture('minecraft:torch')
        self.assertEqual(len(b.tris),12)
        self.assertEqual({min(p[i] for tri in b.tris for p in tri[:3]) for i in [0,2]},{7/16})
        self.assertEqual(max(p[1] for tri in b.tris for p in tri[:3]),10/16)
        self.assertIsNone(hit(b,(.2,.4,-1),(0,0,1)))
        self.assertAlmostEqual(hit(b,(.5,.2,-1),(0,0,1))[0],1+7/16)

    def test_torch_authored_uv(self):
        b=fixture('minecraft:torch')
        high=hit(b,(.5,.6,-1),(0,0,1),alpha=False)
        low=hit(b,(.5,.1,-1),(0,0,1),alpha=False)
        self.assertAlmostEqual(high[1][0],.5)
        self.assertAlmostEqual(high[1][1],.4)
        self.assertAlmostEqual(low[1][1],.9)

    def test_wall_torch_leans_into_cell_and_rotates(self):
        for name,k,positive in [('east',0,True),('west',0,False),('south',2,True),('north',2,False)]:
            b=fixture(f'minecraft:wall_torch[facing={name}]')
            pts=[p for tri in b.tris for p in tri[:3]]
            ordered=sorted(pts,key=lambda p:p[1])
            drift=ordered[-1][k]-ordered[0][k]
            self.assertGreater(drift if positive else -drift,.11)
            self.assertTrue(any(abs(cross(sub(t[1],t[0]),sub(t[2],t[0]))[1])>1e-4
                                and abs(cross(sub(t[1],t[0]),sub(t[2],t[0]))[k])>1e-4 for t in b.tris))

    def test_lantern_variants(self):
        a=fixture('minecraft:lantern[hanging=false,waterlogged=false]')
        b=fixture('minecraft:lantern[hanging=true,waterlogged=false]')
        self.assertEqual((len(a.tris),len(b.tris)),(30,32))
        self.assertEqual(min(p[1] for t in a.tris for p in t[:3]),0)
        self.assertEqual(min(p[1] for t in b.tris for p in t[:3]),1/16)
        self.assertEqual(max(p[1] for t in b.tris for p in t[:3]),1)
        self.assertIsNone(hit(a,(.1,.2,-1),(0,0,1)))
        self.assertAlmostEqual(hit(a,(.5,.25,-1),(0,0,1))[0],1+5/16)

    def test_lantern_chain_transparency(self):
        b=fixture('minecraft:lantern[hanging=true,waterlogged=false]')
        opaque=transparent=0
        for iy in range(40,63):
            for ix in range(20,45):
                p=(ix/64,iy/64,-1)
                proxy=hit(b,p,(0,0,1),alpha=False)
                actual=hit(b,p,(0,0,1))
                if proxy is not None and actual is None:transparent+=1
                if actual is not None:opaque+=1
        self.assertGreater(transparent,0)
        self.assertGreater(opaque,0)

    def test_clip_interval(self):
        b=fixture('minecraft:torch')
        self.assertIsNone(hit(b,(.5,.2,-1),(0,0,1),1,1.25))
        self.assertIsNotNone(hit(b,(.5,.2,-1),(0,0,1),1.4,1.45))

    def test_slab_and_stairs(self):
        b=fixture('minecraft:spruce_slab[type=bottom,waterlogged=false]')
        self.assertIsNone(hit(b,(.5,.75,-1),(0,0,1)))
        stairs=fixture('minecraft:spruce_stairs[facing=east,half=bottom,shape=straight,waterlogged=false]')
        self.assertTrue(bool(hit(stairs,(.2,.7,-1),(0,0,1))) != bool(hit(stairs,(.8,.7,-1),(0,0,1))))

    def test_wall_multipart(self):
        post=fixture('minecraft:cobblestone_wall[north=none,east=none,south=none,west=none,up=true,waterlogged=false]')
        side=fixture('minecraft:cobblestone_wall[north=low,east=none,south=none,west=none,up=true,waterlogged=false]')
        self.assertGreater(len(side.tris),len(post.tris))
        self.assertLess(hit(side,(.5,.5,-1),(0,0,1))[0],hit(post,(.5,.5,-1),(0,0,1))[0])

    def test_binary(self):
        b=ModelBaker(A)
        b.block('minecraft:air')
        b.block('minecraft:torch')
        b.block('minecraft:stone')
        with tempfile.TemporaryDirectory() as temp:
            path=Path(temp)/'x'
            b.write(path)
            raw=path.read_bytes()
        count,tile_base=struct.unpack_from('<II',raw)
        self.assertEqual(count,3)
        self.assertEqual(struct.unpack_from('<IIIIII',raw,8),(0,0,0,12,12,0))
        self.assertEqual(tile_base,2+2*3+WORDS_PER_TRIANGLE*12)
        self.assertEqual(len(raw),4*tile_base+2*1024)
        self.assertEqual(TRIANGLE.unpack_from(raw,4*(2+2*3))[-2],1)
        self.assertEqual(raw[4*tile_base+1024:],A.tex('minecraft:block/torch').tobytes())

if __name__=='__main__':unittest.main()
