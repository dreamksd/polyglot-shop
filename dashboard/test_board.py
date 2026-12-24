import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent


class BoardTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.state = Path(self.dir.name) / "state.json"
        self.env = {**os.environ, "BOARD_STATE": str(self.state)}

    def cli(self, *args):
        return subprocess.run([sys.executable, HERE / "board.py", *args],
                              env=self.env, capture_output=True, text=True)

    def hook(self, **data):
        r = subprocess.run([sys.executable, HERE / "hook.py"], env=self.env,
                           input=json.dumps(data), capture_output=True, text=True)
        self.assertEqual(r.returncode, 0)

    def read(self):
        return json.loads(self.state.read_text())

    def test_plan_is_consistent(self):
        plan = json.loads((HERE / "plan.json").read_text())
        seen, agents = set(), {a["id"] for a in plan["agents"]}
        for t in plan["tasks"]:
            self.assertLessEqual(set(t["deps"]), seen)  # 순환과 오타 방지
            self.assertIn(t["agent"], agents)
            self.assertLess(t["phase"], len(plan["phases"]))
            seen.add(t["id"])
        files = {p.stem for p in (HERE.parent / ".claude/agents").glob("*.md")}
        self.assertEqual(files, agents - {"team-lead"})

    def test_flow_requires_deps_and_review(self):
        self.assertNotEqual(self.cli("start", "T1").returncode, 0)
        self.assertEqual(self.cli("start", "T0").returncode, 0)
        self.assertNotEqual(self.cli("approve", "T0").returncode, 0)
        self.assertEqual(self.cli("review", "T0").returncode, 0)
        self.assertEqual(self.cli("approve", "T0").returncode, 0)
        self.assertEqual(self.cli("start", "T1").returncode, 0)
        self.assertNotEqual(self.cli("progress", "T1", "100").returncode, 0)
        self.assertNotEqual(self.cli("block", "T1").returncode, 0)

    def test_concurrent_updates_are_kept(self):
        self.cli("start", "T0")
        ps = [subprocess.Popen([sys.executable, HERE / "board.py", "progress", "T0", str(i)],
                               env=self.env, stdout=subprocess.DEVNULL) for i in range(20)]
        self.assertEqual([p.wait() for p in ps], [0] * 20)
        self.assertEqual(len(self.read()["events"]), 21)

    def test_hook_tracks_agent(self):
        a = {"agent_id": "x1", "agent_type": "cart"}
        self.hook(hook_event_name="SubagentStart", **a)
        self.hook(hook_event_name="PostToolUse", tool_input={"file_path": str(HERE.parent / "a.cs")}, **a)
        self.hook(hook_event_name="PostToolUse", tool_input={"file_path": "/etc/hosts"}, **a)
        self.hook(hook_event_name="SubagentStart", agent_id="z", agent_type="Explore")
        cart = self.read()["agents"]["cart"]
        self.assertEqual((list(cart["active"]), cart["runs"], cart["files"]), (["x1"], 1, ["a.cs"]))
        self.hook(hook_event_name="SubagentStop", **a)
        self.assertEqual(self.read()["agents"]["cart"]["active"], {})
        self.assertNotIn("Explore", self.read()["agents"])


if __name__ == "__main__":
    unittest.main()
