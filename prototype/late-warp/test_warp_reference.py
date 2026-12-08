import math
import random
import unittest
from warp_reference import *

class LateWarpTests(unittest.TestCase):
    lens=Lens(math.tan(math.radians(45)),math.tan(math.radians(30)))

    def check_pair(self,actual,expected):
        for a,b in zip(actual,expected):
            self.assertAlmostEqual(a,b,places=12)

    def test_identity(self):
        for uv in [(0,0),(1,1),(.25,.75),(.5,.5)]:
            self.check_pair(source_uv(uv,IDENTITY,self.lens,self.lens),uv)
        self.assertTrue(covers_output(IDENTITY,self.lens,self.lens))

    def test_center_yaw_sign_and_pitch_sign(self):
        a=math.radians(2)
        self.assertGreater(source_uv((.5,.5),yaw(a),self.lens,self.lens)[0],.5)
        self.assertGreater(source_uv((.5,.5),pitch(a),self.lens,self.lens)[1],.5)

    def test_same_ray_after_change_of_basis(self):
        rnd=random.Random(6003)
        for _ in range(300):
            o=product(yaw(rnd.uniform(-.2,.2)),pitch(rnd.uniform(-.2,.2)))
            n=product(yaw(rnd.uniform(-.2,.2)),pitch(rnd.uniform(-.2,.2)))
            uv=(rnd.random(),rnd.random())
            src=source_uv(uv,old_from_new(o,n),self.lens,self.lens)
            a=transform(o,self.lens.ray(src))
            b=transform(n,self.lens.ray(uv))
            self.check_pair((x/math.sqrt(dot(a,a)) for x in a),(x/math.sqrt(dot(b,b)) for x in b))

    def test_one_axis_required_x(self):
        a=math.radians(2)
        self.assertAlmostEqual(required_source_lens(yaw(a),self.lens).tan_half_x,math.tan(math.radians(47)))

    def test_required_guard_bounds_all_samples(self):
        rnd=random.Random(102)
        for _ in range(25):
            m=product(yaw(rnd.uniform(-.08,.08)),pitch(rnd.uniform(-.08,.08)))
            exact=required_source_lens(m,self.lens)
            guard=exact.scaled(1.000001)
            self.assertTrue(covers_output(m,self.lens,guard))
            self.assertFalse(covers_output(m,self.lens,exact.scaled(.999999)))
            for x in range(17):
                for y in range(13):
                    self.assertTrue(valid_uv(source_uv((x/16,y/12),m,self.lens,guard)))

    def test_uncovered_border(self):
        m=yaw(math.radians(3))
        self.assertTrue(valid_uv(source_uv((.5,.5),m,self.lens,self.lens)))
        self.assertFalse(valid_uv(source_uv((1,.5),m,self.lens,self.lens)))
        self.assertFalse(covers_output(m,self.lens,self.lens))

    def test_behind_camera(self):
        m=yaw(math.pi)
        self.assertIsNone(source_uv((.5,.5),m,self.lens,self.lens))
        self.assertIsNone(required_source_lens(m,self.lens))

    def test_guard_identity_crop(self):
        uv=(.75,.2)
        self.check_pair(source_uv(uv,IDENTITY,self.lens,self.lens.scaled(1.25)),(.7,.26))

    def test_positive_finite_lens(self):
        for v in (0.,-1.,float("nan"),float("inf")):
            with self.assertRaises(ValueError):
                Lens(v,1.)

if __name__=="__main__":
    unittest.main(verbosity=2)
