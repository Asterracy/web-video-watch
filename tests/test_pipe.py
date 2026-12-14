"""Native tests use only generated colors, no browser or desktop access."""
import base64
import json
from pathlib import Path
import subprocess
import sys
import time
import unittest

WATCH = Path(__file__).resolve().parents[1] / 'scripts/watch'
REGION = '640,360,64,32,320,180'


def ffmpeg(*args, data=None):
    return subprocess.run(['ffmpeg','-v','error',*args,'pipe:1'],input=data,
                          capture_output=True,check=True).stdout


@unittest.skipUnless(sys.platform == 'darwin', 'requires Apple frameworks')
class PipeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.image = ffmpeg('-f','lavfi','-i','color=red:s=640x360,drawbox=x=64:y=32:w=320:h=180:c=blue:t=fill',
                           '-frames:v','1','-f','image2pipe','-vcodec','png')

    def assert_blue(self, data):
        pixels = ffmpeg('-i','pipe:0','-frames:v','1','-f','rawvideo','-pix_fmt','rgb24',data=data)
        self.assertEqual(len(pixels),320*180*3)
        self.assertGreater(min(pixels[2::3]),200)
        self.assertLess(max(pixels[0::3]),40)

    def test_preview(self):
        data = subprocess.check_output([WATCH,'preview','--region',REGION],input=self.image)
        self.assert_blue(data)

    def test_wrong_viewport(self):
        p = subprocess.run([WATCH,'preview','--region','642,360,64,32,320,180'],
                           input=self.image,capture_output=True)
        self.assertNotEqual(p.returncode,0)
        self.assertIn(b'viewport',p.stdout)

    def test_pipe_segments(self):
        encoded = base64.b64encode(self.image).decode()
        with subprocess.Popen([WATCH,'pipe','--region',REGION,'--seconds','4',
                               '--first','1','--segment','2'],
                              stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True) as p:
            self.assertEqual(json.loads(p.stdout.readline())['event'],'session')
            self.assertEqual(json.loads(p.stdout.readline())['event'],'listening')
            start = time.monotonic()
            for i in range(16):
                p.stdin.write(f'{int(time.time()*1000)} {encoded}\n')
                p.stdin.flush()
                time.sleep(max(0,start + (i+1)*0.25 - time.monotonic()))
            stdout,_ = p.communicate('end\n',timeout=10)
        self.assertEqual(p.returncode,0,stdout)
        rows = [json.loads(line) for line in stdout.splitlines()]
        self.assertEqual(rows[-1]['event'],'done')
        clips = sorted((r for r in rows if r['event']=='ready'),key=lambda r:r['start'])
        try:
            self.assertEqual([(r['start'],r['duration']) for r in clips],[(0,1),(1,2),(3,1)])
            for r in clips:
                self.assertEqual(r['audio'],'off')
                self.assert_blue(Path(r['path']).read_bytes())
        finally:
            if clips:
                subprocess.check_output([WATCH,'ack',*[r['path'] for r in clips]])
