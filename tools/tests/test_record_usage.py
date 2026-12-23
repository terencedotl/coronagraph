"""Offline exporter fixture tests. Never invokes Claude and never reads a user profile."""
import concurrent.futures
import json
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "record-usage.py"

class CollectTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.out = Path(self.temp.name) / "usage.json"

    def capture(self, sid, i=10, rate_limits=None):
        payload = {"session_id": sid, "context_window": {"total_input_tokens": i, "total_output_tokens": 5},
                   "cost": {"total_cost_usd": 0.0123}, "model": {"id": "model-fixture"},
                   "transcript_path": "never-follow", "cwd": "private-directory", "token": "never-store"}
        if rate_limits is not None:
            payload["rate_limits"] = rate_limits
        return subprocess.run([sys.executable, str(SCRIPT), str(self.out)], input=json.dumps(payload),
                              text=True, capture_output=True)

    def test_roundtrip(self):
        with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
            result = list(pool.map(self.capture, ["a", "b", "c"]))
        self.assertTrue(all(r.returncode == 0 and not r.stdout for r in result))
        self.assertEqual(self.capture("a", i=99).returncode, 0)
        doc = json.loads(self.out.read_bytes())
        self.assertEqual(doc["format"], "coronagraph.claude-status.v1")
        self.assertEqual(set(r["session_id"] for r in doc["sessions"]), {"a","b","c"})
        self.assertEqual(len(doc["sessions"]), 3)
        self.assertEqual(doc["sessions"][0]["context_window"]["total_input_tokens"], 99)
        for bad in ("never-follow", "private-directory", "never-store"):
            self.assertNotIn(bad, self.out.read_text())
        self.assertEqual(stat.S_IMODE(self.out.stat().st_mode), 0o600)

    def test_copy_only_official_subscription_fields(self):
        limit = {"five_hour": {"used_percentage": 0, "resets_at": 4102444800, "extra": "discard-me"},
                 "seven_day": {"used_percentage": False, "resets_at": 4102444801},
                 "spend_limit": {"used_percentage": 23, "used_usd": 1}}
        self.assertEqual(self.capture("a", rate_limits=limit).returncode, 0)
        blob = json.loads(self.out.read_text())
        first = blob["sessions"][0]
        self.assertEqual(first["rate_limits"], {"five_hour": {"used_percentage": 0, "resets_at": 4102444800},
                                               "seven_day": {"resets_at": 4102444801}})
        first["worktree"] = "discard-me"
        self.out.write_text(json.dumps(blob))
        self.assertEqual(self.capture("b").returncode, 0)
        saved = self.out.read_text()
        self.assertNotIn("discard-me", saved)
        self.assertNotIn("rate_limits", json.loads(saved)["sessions"][0])

    def test_does_not_clobber_foreign_file(self):
        self.out.write_text('{"a":"private"}')
        self.assertNotEqual(self.capture("session").returncode, 0)
        self.assertEqual(self.out.read_text(), '{"a":"private"}')

    def test_invalid_usage_never_becomes_zero(self):
        self.assertNotEqual(self.capture("s", i=-1).returncode, 0)
        self.assertFalse(self.out.exists())

if __name__ == "__main__":
    unittest.main()
