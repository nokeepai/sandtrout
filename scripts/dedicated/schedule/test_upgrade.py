"""A queue that 0.2.0's scheduler wrote, opened by this one. fixtures/queue-0.2.0.sql is made up."""
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest

HERE = Path(__file__).parent
TOOL = [sys.executable, "-IB", str(HERE / "tako-schedule")]


class Upgrade(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.home = Path(folder.name)
        self.shop = self.home / "work/shop"
        self.shop.mkdir(parents=True)
        (self.home / ".tako-schedule").mkdir(mode=0o700)
        queue = sqlite3.connect(self.home / ".tako-schedule/queue.db")
        queue.executescript((HERE / "fixtures/queue-0.2.0.sql").read_text())
        queue.close()
        os.chmod(self.home / ".tako-schedule/queue.db", 0o600)

    def run_tool(self, *args):
        done = subprocess.run([*TOOL, *args], env={"HOME": str(self.home), "PATH": "/usr/bin:/bin"}, capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        return json.loads(done.stdout) if done.stdout.strip() else None

    def jobs(self):
        return {job["name"]: job for job in self.run_tool("list")["jobs"]}

    def test_every_task_is_there_with_its_time_and_switch(self):
        jobs = self.jobs()
        self.assertEqual(set(jobs), {"hourly", "off", "by-hand", "cut-off"})
        self.assertEqual((jobs["hourly"]["enabled"], jobs["hourly"]["next_at"], jobs["hourly"]["every_minutes"]), (True, 4000000000, 60))
        self.assertFalse(jobs["off"]["enabled"])
        self.assertTrue(jobs["by-hand"]["queued"])

    def test_a_run_asked_for_before_happens_once_and_one_cut_off_is_not_repeated(self):
        for _ in range(3):
            self.run_tool("serve", "--once")
        self.assertEqual((self.shop / "by-hand.txt").read_text().split(), ["ran"])
        self.assertFalse((self.shop / "cut-off.txt").exists())
        self.assertFalse((self.shop / "hourly.txt").exists(), "not due yet")
        self.assertEqual(self.jobs()["cut-off"]["last_run"]["state"], "interrupted")


if __name__ == "__main__":
    unittest.main()
