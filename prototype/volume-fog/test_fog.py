import math, random, unittest

BETA,SCALE=0.008,35.0
def factor(x):
    return 1-x*(.5-x*(1/6-x/24)) if x<.01 else (1-math.exp(-x))/x

def tau(y,dy,length):
    if length<=0:return 0.
    lo,hi=sorted((y,y+dy*length))
    if hi<=0:return BETA*length
    upper=length if lo>=0 else length*hi/(hi-lo)
    return BETA*(length-upper+upper*math.exp(-max(lo,0)/SCALE)*factor((hi-max(lo,0))/SCALE))

def witness(y,dy,length,n=16384):
    return BETA*length/n*sum(math.exp(-max(y+dy*length*(i+.5)/n,0)/SCALE) for i in range(n))

class Checks(unittest.TestCase):
    def test_numerical_reference(self):
        rng=random.Random(548076)
        for _ in range(160):
            y,dy,l=rng.uniform(-60,270),rng.uniform(-1,1),rng.uniform(.001,1024.)
            self.assertAlmostEqual(tau(y,dy,l),witness(y,dy,l),delta=3e-7)

    def test_same_ray_split_is_invariant(self):
        for y,dy,l in [(3,-1.,33),(-10,.2,122.),(50,-.005,952.),(-4,.91,49.),(1,0,912.)]:
            for part in (.03,.21,.52,.91):
                self.assertAlmostEqual(tau(y,dy,l),tau(y,dy,l*part)+tau(y+dy*l*part,dy,l*(1-part)),places=10)

    def test_emergence_at_base_is_continuous(self):
        for d in (0,-.02,.02):
            a=tau(-1e-7,d,15.); b=tau(1e-7,d,15.)
            self.assertAlmostEqual(a,b,places=8)

    def test_horizontal_is_exact_at_every_altitude(self):
        for y in (-3,0,10,50,150):
            self.assertAlmostEqual(tau(y,0,65.),BETA*65.*math.exp(-max(y,0)/SCALE))

    def test_photometric_budget_and_near_far(self):
        for y in (-1.,0.,25.,75.):
            near=math.exp(-tau(y,0,8.))
            far=math.exp(-tau(y,0,150.))
            self.assertGreater(near,.93);self.assertLess(far,near)
        self.assertLess(math.exp(-tau(0,0,150)),.31)
        for optical in (0.,1e-7,.005,.1,1.,20.):
            self.assertAlmostEqual(math.exp(-optical)+optical*factor(optical),1.,places=11)

    def test_zenith_and_horizon_transmission(self):
        self.assertAlmostEqual(tau(0,1,1024),BETA*SCALE,places=9)
        self.assertLess(math.exp(-tau(0,0,1024)),.00028)

if __name__=='__main__':
    test_run=unittest.main(exit=False,verbosity=2)
    for altitude in (0,20,50):
        print('transmittance at height',altitude,
              'by distance 8, 40, 150, 300:',[round(math.exp(-tau(altitude,0,d)),4) for d in (8,40,150,300)])
    raise SystemExit(not test_run.result.wasSuccessful())
