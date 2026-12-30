"""부하 테스트 페이지 검사. 가짜 load.sh와 가짜 docker만 쓴다.  python3 -m unittest discover -s deploy/server/loadtest"""

import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
PASSWORD = "test-password"
FAKE = r"""#!/bin/bash
echo "$* users=$LOAD_USERS members=$LOAD_MEMBERS seconds=$LOAD_DURATION_SECONDS password=${LOADTEST_PASSWORD-none}" >>"$CTL/calls"
[[ $2 == run ]] || { rm -f "$CTL/outside"; exit 0; }
[[ ! -e $CTL/refuse ]] || { echo "여유 메모리가 100MB뿐이라 실행하지 않음" >&2; exit 1; }
result() { echo '{"msg":"가상 트래픽 결과","requests":99,"failures":0,"failure_rate":0.0,"p50_ms":9,"p95_ms":900,"p99_ms":999,"orders":2,"crashes":0,"reasons":[],"shopping":{"requests":40,"failures":0,"failure_rate":0.0,"p50_ms":5,"p95_ms":20,"p99_ms":30}}'; }
trap 'result; sleep 0.3; echo "정리: 가상 회원 5명"; echo cleaned >>"$CTL/calls"; exit 143' TERM
echo '{"msg":"가상 트래픽 시작"}'
echo '{"msg":"가상 트래픽 진행","seconds":2.0,"users":10,"requests":20,"failures":0,"rps":10.0,"p95_ms":21,"orders":1}'
[[ ! -e $CTL/long ]] || { sleep 60 >/dev/null 2>&1 & wait; }
result
[[ ! -e $CTL/dirty ]] || { echo "가상 트래픽의 데이터를 모두 지우지 못함. 다시 실행하세요" >&2; exit 1; }
echo "정리: 가상 회원 5명"
"""

DOCKER = r"""#!/bin/sh
case "$1 $2" in
  "ps -q") [ ! -e "$CTL/outside" ] || echo abc ;;
  "ps --filter") cat "$CTL/containers" ;;
  "exec polyglot-shop-prometheus-1") echo x >>"$CTL/asked"; cat "$CTL/metrics" ;;
  *) exit 1 ;;
esac
"""


def sample(value, **labels):
    return {"metric": labels, "value": [1, str(value)]}


class PageTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dir = Path(folder.name)
        for name, text in (("load.sh", FAKE), ("docker", DOCKER)):
            (self.dir / name).write_text(text)
            (self.dir / name).chmod(0o755)
        self.serve()

    def serve(self, **extra):
        port = 20000 + os.getpid() % 20000
        self.url = f"http://127.0.0.1:{port}"
        self.env = {
            "PATH": f"{self.dir}:{os.environ['PATH']}", "HOME": str(self.dir), "CTL": str(self.dir), "LOADTEST_PORT": str(port),
            "LOADTEST_SCRIPT": str(self.dir / "load.sh"), "LOADTEST_HISTORY": str(self.dir / "history.json"),
            "LOADTEST_PASSWORD": PASSWORD,
        } | extra
        self.server = subprocess.Popen([sys.executable, "-I", str(HERE / "server.py")], env=self.env)
        self.addCleanup(self.server.wait)
        self.addCleanup(self.server.kill)
        self.until(self.reachable)

    def reachable(self):
        try:
            return self.state()
        except urllib.error.URLError:
            return None

    def until(self, check):
        end = time.monotonic() + 10
        while time.monotonic() < end:
            if value := check():
                return value
            time.sleep(0.05)
        self.fail("기다려도 조건이 맞지 않음")

    def state(self):
        with urllib.request.urlopen(self.url + "/api/state", timeout=5) as r:
            return json.load(r)

    def post(self, path, body=None, password=PASSWORD, raw=None):
        headers = {"X-Loadtest-Password": password} if password else {}
        data = raw if raw is not None else json.dumps(body or {}).encode()
        try:
            with urllib.request.urlopen(urllib.request.Request(self.url + path, data, headers), timeout=10) as r:
                return r.status
        except urllib.error.HTTPError as e:
            with e:
                self.assertTrue(json.load(e)["error"])
                return e.code

    def begin(self, users=30, seconds=60):
        self.assertEqual(self.post("/api/start", {"users": users, "seconds": seconds}), 200)

    def ended(self):
        return self.until(lambda: (s := self.state()) and not s["active"] and s["current"]["ended"] and s)

    def calls(self):
        path = self.dir / "calls"
        return path.read_text().splitlines() if path.exists() else []

    def test_run_and_history(self):
        self.begin()
        s = self.ended()
        self.assertEqual(self.calls(), ["prod run users=30 members=5 seconds=60 password=none"])
        self.assertEqual((s["current"]["status"], s["current"]["message"]), ("done", "정리: 가상 회원 5명"))
        self.assertEqual((s["current"]["result"]["requests"], s["current"]["result"]["p95_ms"]), (40, 20))
        point = s["current"]["points"][0]
        self.assertEqual((point["rps"], point["p95_ms"]), (10.0, 21))
        self.assertTrue(0 <= point["cpu"] <= 100 and 0 < point["memory"] < 100)
        self.begin(users=2)
        self.assertEqual([h["users"] for h in self.ended()["history"]], [2, 30])
        self.assertIn("users=2 members=2", self.calls()[-1])
        self.server.terminate()
        self.assertEqual(self.server.wait(10), 0)
        self.serve()
        self.assertEqual([h["users"] for h in self.state()["history"]], [2, 30])

    def test_only_with_password_and_valid_numbers(self):
        self.assertEqual(self.post("/api/start", {"users": 10, "seconds": 60}, password=None), 401)
        self.assertEqual(self.post("/api/stop", password="wrong"), 401)
        for users, seconds in ((0, 60), (101, 60), (10, 29), (10, 601), ("10", 60), (True, 60), (1.5, 60), (None, 60)):
            self.assertEqual(self.post("/api/start", {"users": users, "seconds": seconds}), 400)
        for raw in (b"", b"[]", b"{", b"x" * 1001):
            self.assertEqual(self.post("/api/start", raw=raw), 400)
        self.assertEqual(self.calls(), [])

    def test_stop_and_one_at_a_time(self):
        (self.dir / "long").touch()
        self.begin()
        self.until(lambda: self.state()["current"]["points"])
        self.assertEqual(self.post("/api/start", {"users": 1, "seconds": 60}), 409)
        self.assertEqual(self.post("/api/stop"), 200)
        s = self.ended()
        self.assertEqual((s["current"]["status"], self.calls()[-1], len(s["history"])), ("stopped", "cleaned", 1))

    def test_server_shutdown_cleans_up(self):
        (self.dir / "long").touch()
        self.begin()
        self.until(lambda: self.state()["current"]["points"])
        self.server.send_signal(signal.SIGTERM)
        self.assertEqual(self.server.wait(10), 0)
        self.assertEqual(self.calls()[-1], "cleaned")

    def test_failures_are_shown(self):
        (self.dir / "refuse").touch()
        self.begin()
        s = self.ended()
        self.assertEqual((s["current"]["status"], s["history"]), ("failed", []))
        self.assertIn("여유 메모리", s["current"]["message"])
        (self.dir / "refuse").unlink()
        (self.dir / "dirty").touch()
        self.begin()
        s = self.ended()
        self.assertEqual(s["current"]["status"], "failed")
        self.assertIn("모두 지우지 못함", s["current"]["message"])

    def test_leftover_run_can_be_stopped(self):
        (self.dir / "outside").touch()
        self.until(lambda: self.state()["outside"])
        self.assertEqual(self.post("/api/stop"), 200)
        self.assertTrue(self.calls()[-1].startswith("prod stop"))
        self.assertFalse(self.state()["outside"])

    def map(self):
        with urllib.request.urlopen(self.url + "/api/map", timeout=5) as r:
            return json.load(r)

    def test_map(self):
        catalog, cart = "shop.catalog.v1.ProductCatalogService", "shop.cart.v1.CartService"
        (self.dir / "metrics").write_text(json.dumps([
            sample(5, kind="http_rate", service="frontend"),
            sample(0.0123, kind="http_p95", service="frontend"),
            sample(2, kind="rpc_rate", service="frontend", rpc_method=f"{catalog}/ListProducts"),
            sample(1.5, kind="rpc_rate", service="frontend", rpc_method=f"{catalog}/GetProduct"),
            sample(0.5, kind="rpc_failed", service="frontend", rpc_method=f"{catalog}/GetProduct"),
            sample(0.02, kind="rpc_p95", service="frontend", target="catalog"),
            sample(0, kind="rpc_rate", service="order", rpc_method=f"{cart}/GetCart"),
            sample("NaN", kind="rpc_p95", service="order", target="cart"),
            sample(3, kind="db_rate", service="user", db_system_name="postgresql"),
            sample(4, kind="db_rate", service="cart", db_system_name="redis"),
        ]))
        (self.dir / "containers").write_text(
            "frontend Up 2 hours (healthy)\ncart Up 2 hours (unhealthy)\nuser Restarting (1) 3 seconds ago\nredis Up 1 second (health: starting)\n")
        got = self.map()
        self.assertEqual(got["edges"], {
            "visitor>frontend": {"rate": 5, "failed": 0, "p95_ms": 12.3, "calls": {}},
            "frontend>productcatalog": {"rate": 3.5, "failed": 0.5, "p95_ms": 20, "calls": {"ListProducts": 2, "GetProduct": 1.5}},
            "order>cart": {"rate": 0, "failed": 0, "p95_ms": None, "calls": {}},
            "user>postgres": {"rate": 3, "failed": 0, "p95_ms": None, "calls": {}},
            "cart>redis": {"rate": 4, "failed": 0, "p95_ms": None, "calls": {}},
        })
        self.assertEqual({n for n, s in got["nodes"].items() if s == "down"}, {"productcatalog", "order", "recommendation", "postgres"})
        self.assertEqual([got["nodes"][n] for n in ("frontend", "redis", "cart", "user")], ["up", "up", "unhealthy", "unhealthy"])
        self.map()
        self.assertEqual((self.dir / "asked").read_text(), "x\n", "5초 안에는 다시 묻지 않음")

    def test_map_without_monitoring(self):
        self.assertEqual(self.map(), {"nodes": None, "edges": None})

    def test_short_password_is_refused(self):
        for password in ("", "7chars!"):
            done = subprocess.run(
                [sys.executable, "-I", str(HERE / "server.py")], env=self.env | {"LOADTEST_PASSWORD": password}, capture_output=True, timeout=10)
            self.assertEqual(done.returncode, 2)


if __name__ == "__main__":
    unittest.main()
