"""Exercise the CLI in a temporary home. No screen access required."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

WATCH = Path(__file__).resolve().parents[1] / "scripts/watch"


class WatchTests(unittest.TestCase):
    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        self.home = Path(home.name)
        self.run_dir = self.home / "Library/Caches/web-video-watch/run-test1234"
        self.run_dir.mkdir(parents=True)
        self.clip = self.run_dir / "0000.mp4"
        self.clip.touch()

    def cli(self, *args, success=True):
        p = subprocess.run([sys.executable, WATCH, *args], capture_output=True,
                           env=dict(os.environ, HOME=str(self.home)), text=True, timeout=5)
        self.assertEqual(p.returncode == 0, success, p.stdout + p.stderr)
        return [json.loads(line) for line in p.stdout.splitlines()]

    def test_ack(self):
        self.assertEqual(self.cli("ack", self.clip)[0]["event"], "removed")
        self.assertFalse(self.run_dir.exists())

    def test_active_session(self):
        (self.run_dir / ".active").touch()
        self.cli("ack", self.clip)
        self.assertTrue(self.run_dir.exists())
        self.assertFalse(self.clip.exists())

    def test_reject_unrelated_files_before_removing_any(self):
        outside = self.home / "0000.mp4"
        outside.touch()
        link = self.run_dir / "0001.mp4"
        link.symlink_to(outside)
        partial = self.run_dir / "0002.partial"
        partial.touch()
        for bad in (outside, link, partial):
            self.cli("ack", self.clip, bad, success=False)
            self.assertTrue(bad.exists())
            self.assertTrue(self.clip.exists())

    def test_expire_only_media(self):
        other = self.run_dir / "notes.txt"
        other.touch()
        self.cli("_expire", self.run_dir, "0")
        self.assertTrue(other.exists())
        self.assertFalse(self.clip.exists())

    def test_duration_limits(self):
        for seconds in ("0", "601"):
            self.cli("record", "--window", "1", "--size", "800x600",
                     "--crop", "0,0,800,600", "--seconds", seconds, success=False)
