import json, pathlib, struct, sys, tempfile, unittest
from PIL import Image
from bake_atlas import Assets, bake, FACES, parse_state
JAR=sys.argv.pop(1)
ASSETS=Assets(JAR)
def hashes(faces):
    return [im.tobytes() if im is not None else None for im in faces]
class AtlasTest(unittest.TestCase):
    def test_ore_exact(self):
        tiles, reason=ASSETS.block('minecraft:iron_ore')
        want=ASSETS.tex('minecraft:block/iron_ore').tobytes()
        self.assertEqual(reason,'cube')
        self.assertEqual(hashes(tiles),[want]*6)
    def test_grass(self):
        a,why=ASSETS.block('minecraft:grass_block[snowy=false]')
        self.assertEqual(why,'cube')
        self.assertEqual(a[3].tobytes(),ASSETS.tex('minecraft:block/dirt').tobytes())
        self.assertEqual(a[2].size,(16,16))
        self.assertNotEqual(a[2].tobytes(),a[3].tobytes())
        self.assertNotEqual(a[0].tobytes(),ASSETS.tex('minecraft:block/grass_block_side').tobytes())
    def test_log_axes(self):
        for axis,faces in [('x',(0,1)),('y',(2,3)),('z',(4,5))]:
            tiles,reason=ASSETS.block('minecraft:oak_log[axis='+axis+']')
            end=sorted(ASSETS.tex('minecraft:block/oak_log_top').getdata())
            self.assertEqual(reason,'cube')
            self.assertEqual(tuple(i for i in range(6) if sorted(tiles[i].getdata())==end),faces)
    def test_missing_state_defaults(self):
        self.assertEqual(hashes(ASSETS.block('minecraft:oak_log')[0]),
                         hashes(ASSETS.block('minecraft:oak_log[axis=y]')[0]))
    def test_leaf_tint(self):
        raw=ASSETS.tex('minecraft:block/oak_leaves').getdata()
        faces,status=ASSETS.block('minecraft:oak_leaves[distance=1,persistent=false,waterlogged=false]')
        self.assertEqual(status,'cube')
        final=faces[3].getdata()
        self.assertNotEqual(list(raw),list(final))
        self.assertEqual([p[3] for p in raw],[p[3] for p in final])
    def test_sprites_with_translucent_metadata(self):
        faces,status=ASSETS.block('minecraft:black_stained_glass')
        want=ASSETS.tex('minecraft:block/black_stained_glass').tobytes()
        self.assertEqual(status,'cube')
        self.assertEqual(hashes(faces),[want]*6)
    def test_slab_explicit(self):
        faces,status=ASSETS.block('minecraft:spruce_slab[type=bottom,waterlogged=false]')
        self.assertEqual(status,'texture only')
        self.assertTrue(all(im is not None for im in faces))
    def test_missing_mod_explicit(self):
        self.assertEqual(ASSETS.block('other:fake_block'),([None]*6,'flat fallback'))
    def test_orientation(self):
        test=Image.new('RGBA',(16,16))
        for y in range(16):
            for x in range(16):test.putpixel((x,y),(x,y,0,255))
        self.assertEqual(ASSETS.orient(test,'north','east',0,90,0,False).getpixel((0,0)),(0,0,0,255))
        self.assertEqual(ASSETS.orient(test,'up','up',0,180,0,False).getpixel((0,0)),(15,15,0,255))
    def test_binary_abi(self):
        states=['minecraft:air','minecraft:iron_ore','minecraft:grass_block[snowy=false]','other:missing']
        with tempfile.TemporaryDirectory() as tmp:
            path=pathlib.Path(tmp)/'atlas.bin'
            tiles,status=bake(ASSETS,states,path)
            d=path.read_bytes()
        ints=struct.unpack('<'+'I'*(len(d)//4),d)
        self.assertEqual(ints[0],4)
        self.assertEqual(len(d),(1+4*6+256*tiles)*4)
        self.assertEqual(ints[1:7],(0,)*6)
        self.assertTrue(ints[7] and ints[7:13]==(ints[7],)*6)
        self.assertEqual(ints[19:25],(0,)*6)
        base=4*(1+24+256*ints[7])
        self.assertEqual(d[base:base+1024],ASSETS.tex('minecraft:block/iron_ore').tobytes())
if __name__=='__main__':unittest.main()
