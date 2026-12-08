import unittest
from pbench import parse
def sample():
    return ('PBENCH frame=1 width=640 height=360 renderer_owned_vk_bytes=2\n'
            'PBENCH frame=2 width=640 height=360 renderer_owned_vk_bytes=4\n'
            'PBENCH present frame=1 app_interval_ns=0 app_frame_cpu_span_ns=10\n'
            'PBENCH present frame=2 app_interval_ns=30 app_frame_cpu_span_ns=30\n'
            'PBENCH gpu frame=2 stage=TRACE begin_tick=200 end_tick=400 duration_ns=200\n'
            'PBENCH closed frames=2 missed_samples=0 mode=gpu\n')
class BenchTest(unittest.TestCase):
    def test_warm_frame(self):
        result=parse(sample(),1,1,["TRACE"])
        self.assertEqual(result["extent"],(640,360))
        self.assertEqual(result["gpu_brackets_ms"]["TRACE"]["p50"],.0002)
    def test_missing_stage(self):
        with self.assertRaisesRegex(ValueError,"RR_EVAL not observed"):parse(sample(),1,1,["RR_EVAL"])
    def test_only_confirmed_publications_count(self):
        submitted=sample()+"PBENCH as_submit generation=1 sections=16 queue=compute\n"
        self.assertFalse(parse(submitted,1,1)["actual_async_scene_result"])
        self.assertTrue(parse(submitted+"PBENCH as_publish generation=1 sections=16\n",1,1)["actual_async_scene_result"])
    def test_missing_frame(self):
        with self.assertRaisesRegex(ValueError,"Incomplete Present"):parse(sample().replace('frames=2','frames=3'),1,1)
    def test_empty_work(self):
        with self.assertRaisesRegex(ValueError,"empty"):parse(sample()+"PBENCH as_submit generation=1 sections=0 queue=compute",1,1)
if __name__ == "__main__": unittest.main()
