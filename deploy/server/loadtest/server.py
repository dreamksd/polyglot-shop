#!/usr/bin/env python3
"""부하 테스트 페이지. 용량을 골라 운영 쇼핑몰에 load.sh를 실행하고 진행 상황을 보여준다.

보는 것은 누구나, 시작과 중지는 LOADTEST_PASSWORD를 아는 사람만 할 수 있다.
가상 회원과 주문을 지우는 일은 load.sh가 한다. 표준 라이브러리만 쓴다.
"""

import hmac
import json
import math
import os
import signal
import subprocess
import sys
import threading
import time
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = Path.home() / "polyglot-shop-deploy"
USERS = (1, 100)  # loadgenerator가 받는 범위
SECONDS = (30, 600)
MEMBERS = 5  # 가입 제한(IP마다 1시간 30회)이 있어 주문하는 회원은 늘리지 않는다.
MAX_HISTORY = 20
RESULT_FIELDS = ("requests", "failures", "failure_rate", "p50_ms", "p95_ms", "p99_ms")


# 서비스 연결도에 쓰는 최근 트래픽. 서비스는 지표를 15초마다 보내므로 그 세 배를 본다.
WINDOW = "45s"
SERVICES = ("frontend", "productcatalog", "user", "cart", "order", "recommendation", "postgres", "redis")
RPC_NAMES = {"catalog": "productcatalog"}  # shop.<이름>.v1과 서비스 이름이 다른 것
FAILED_RPC = "UNKNOWN|DEADLINE_EXCEEDED|UNIMPLEMENTED|INTERNAL|UNAVAILABLE|DATA_LOSS"  # 알림 규칙과 같다.


def _queries() -> str:
    """한 번에 묻도록 묶는다. kind로 구분하고, 받는 쪽은 rpc_method나 db_system_name으로 안다."""
    rpc, http, db = (f"{name}_duration_seconds" for name in ("rpc_client_call", "http_server_request", "db_client_operation"))
    parts = []
    for source, by, failed in (
        (rpc, "service, rpc_method", f'rpc_status_code=~"{FAILED_RPC}"'),
        (http, "service", 'http_response_status_code=~"5.."'),
        (db, "service, db_system_name", 'error_type!=""'),
    ):
        kind = source.split("_")[0]
        parts.append((f"{kind}_rate", f"sum by ({by}) (rate({source}_count[{WINDOW}]))"))
        parts.append((f"{kind}_failed", f"sum by ({by}) (rate({source}_count{{{failed}}}[{WINDOW}]))"))
        buckets = f"sum by ({by}, le) (rate({source}_bucket[{WINDOW}]))"
        if source == rpc:
            by_target = f'label_replace({buckets}, "target", "$1", "rpc_method", "shop[.]([a-z]+)[.].*")'
            buckets = f"sum by (service, target, le) ({by_target})"
        parts.append((f"{kind}_p95", f"histogram_quantile(0.95, {buckets})"))
    return " or ".join(f'label_replace({query}, "kind", "{kind}", "", "")' for kind, query in parts)


QUERIES = _queries()


class Refused(Exception):
    def __init__(self, status: int, message: str):
        super().__init__(message)
        self.status = status


def now() -> str:
    return datetime.now().astimezone().isoformat(timespec="seconds")


class Machine:
    """서버 전체의 CPU와 메모리 사용률(%)."""

    def __init__(self):
        self.before = self._cpu()

    @staticmethod
    def _cpu() -> tuple[int, int]:
        ticks = [int(n) for n in Path("/proc/stat").read_text().split("\n", 1)[0].split()[1:9]]
        return sum(ticks), ticks[3] + ticks[4]  # 전체, 쉰 시간

    def sample(self) -> dict:
        total, idle = self._cpu()
        spent = total - self.before[0]
        cpu = 100 * (1 - (idle - self.before[1]) / spent) if spent > 0 else 0
        self.before = total, idle
        memory = dict(line.split(":") for line in Path("/proc/meminfo").read_text().splitlines())
        size, free = (int(memory[key].split()[0]) for key in ("MemTotal", "MemAvailable"))
        return {"cpu": round(max(0, cpu), 1), "memory": round(100 * (1 - free / size), 1)}


class Map:
    """서비스 사이의 트래픽과 컨테이너 상태. 보는 사람이 많아도 5초에 한 번만 조회한다."""

    def __init__(self, project: str):
        self.project = project
        self.lock = threading.Lock()
        self.cached = (0.0, b"")

    def get(self) -> bytes:
        with self.lock:
            at, body = self.cached
            if not body or time.monotonic() - at > 5:
                body = json.dumps({"nodes": self._nodes(), "edges": self._edges()}, ensure_ascii=False).encode()
                self.cached = (time.monotonic(), body)
            return body

    @staticmethod
    def _docker(*args: str) -> str | None:
        try:
            done = subprocess.run(["docker", *args], capture_output=True, text=True, timeout=8, stdin=subprocess.DEVNULL)
        except (OSError, subprocess.TimeoutExpired):
            return None
        return None if done.returncode else done.stdout

    def _nodes(self) -> dict | None:
        listed = self._docker(
            "ps", "--filter", f"label=com.docker.compose.project={self.project}",
            "--filter", "label=com.docker.compose.oneoff=False",
            "--format", '{{.Label "com.docker.compose.service"}} {{.Status}}',
        )
        if listed is None:
            return None
        up = dict(line.split(" ", 1) for line in listed.splitlines() if " " in line)
        return {
            name: "down" if name not in up else "unhealthy" if "(unhealthy)" in up[name] or up[name].startswith("Restarting") else "up"
            for name in SERVICES
        }

    def _edges(self) -> dict | None:
        """{"보내는 쪽>받는 쪽": {rate, failed, p95_ms, calls}}. 지표를 읽지 못하면 None."""
        # Prometheus는 포트를 열지 않으므로 컨테이너 안에서 묻는다.
        answer = self._docker(
            "exec", f"{self.project}-prometheus-1", "promtool", "query", "-o", "json", "instant", "http://127.0.0.1:9090", QUERIES
        )
        try:
            samples = json.loads(answer or "")
            edges = {}
            for sample in samples:
                labels, value = sample["metric"], float(sample["value"][1])
                protocol, kind = labels["kind"].split("_")
                source, call = labels["service"], ""
                if protocol == "http":
                    source, target = "visitor", labels["service"]
                elif protocol == "db":
                    target = {"postgresql": "postgres"}.get(labels["db_system_name"], labels["db_system_name"])
                else:
                    name = labels.get("target") or labels["rpc_method"].split(".")[1]
                    target, call = RPC_NAMES.get(name, name), labels.get("rpc_method", "").rpartition("/")[2]
                if not math.isfinite(value):
                    continue  # 요청이 없으면 p95가 NaN이다.
                edge = edges.setdefault(f"{source}>{target}", {"rate": 0.0, "failed": 0.0, "p95_ms": None, "calls": {}})
                if kind == "p95":
                    edge["p95_ms"] = round(value * 1000, 1)
                    continue
                edge[kind] = round(edge[kind] + value, 3)
                if call and kind == "rate" and value > 0:
                    edge["calls"][call] = round(value, 3)
            return edges
        except (ValueError, KeyError, IndexError, TypeError):
            return None


class Runner:
    """한 번에 하나의 부하 테스트를 실행한다."""

    def __init__(self, command: list[str], container: str, history: Path):
        self.command, self.container, self.history_file = command, container, history
        self.lock = threading.Lock()
        self.process = None
        self.closing = False
        self.current = None  # 실행 중이거나 마지막으로 끝난 시험
        self.outside = (0.0, False)
        try:
            self.history = json.loads(history.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            self.history = []

    def start(self, users: int, seconds: int) -> None:
        with self.lock:
            if self.closing:
                raise Refused(503, "페이지 서버가 종료되는 중입니다")
            if self.process:
                raise Refused(409, "이미 부하 테스트가 실행 중입니다")
            env = {k: v for k, v in os.environ.items() if k != "LOADTEST_PASSWORD"}
            env |= {"LOAD_USERS": str(users), "LOAD_MEMBERS": str(min(MEMBERS, users)), "LOAD_DURATION_SECONDS": str(seconds)}
            try:
                self.process = subprocess.Popen(
                    [*self.command, "run"], env=env, text=True, encoding="utf-8", errors="replace",
                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                    start_new_session=True,
                )
            except OSError:
                raise Refused(503, "load.sh를 실행하지 못했습니다. 쇼핑몰이 배포되어 있는지 확인하세요") from None
            self.current = {
                "users": users, "seconds": seconds, "started": now(), "status": "starting",
                "points": [], "result": None, "message": "",
            }
            threading.Thread(target=self._follow, args=(self.process, self.current)).start()

    def _follow(self, process, run: dict) -> None:
        machine, notes = Machine(), []
        for line in process.stdout:
            try:
                record = json.loads(line)
                message = record["msg"]
            except (ValueError, KeyError, TypeError):
                notes.append(line.strip())
                continue
            with self.lock:
                if message == "가상 트래픽 시작" and run["status"] == "starting":
                    run["status"] = "running"
                elif message == "가상 트래픽 진행":
                    fields = ("seconds", "users", "requests", "failures", "rps", "p95_ms", "orders")
                    run["points"].append({key: record[key] for key in fields} | machine.sample())
                elif message == "가상 트래픽 결과":
                    # 장바구니를 한꺼번에 비우는 요청은 뺀 수치를 쓴다. 바로 멈추면 없을 수 있다.
                    numbers = record.get("shopping") or record
                    run["result"] = {key: numbers[key] for key in RESULT_FIELDS} | {
                        "orders": record["orders"], "crashes": record["crashes"], "reasons": record["reasons"][:5],
                    }
                    if run["status"] != "stopping":
                        run["status"] = "cleaning"
        code = process.wait()
        with self.lock:
            stopped = run["status"] == "stopping"
            # 정리에 실패하면 load.sh의 종료 코드가 1이고 안내에 clean 명령이 나온다.
            dirty = any("모두 지우지 못함" in note for note in notes)
            run["status"] = "failed" if dirty or not (stopped or run["result"]) else "stopped" if stopped else "done" if code == 0 else "bad"
            run["message"] = " / ".join(notes[-3:])
            run["ended"] = now()
            self.process = None
            if run["result"]:
                self.history = [{k: v for k, v in run.items() if k != "points"}, *self.history][:MAX_HISTORY]
                self._save()

    def _save(self) -> None:
        temporary = self.history_file.with_suffix(".tmp")
        try:
            temporary.write_text(json.dumps(self.history, ensure_ascii=False), encoding="utf-8")
            temporary.replace(self.history_file)
        except OSError as e:
            print(f"기록을 저장하지 못함: {e}", file=sys.stderr, flush=True)

    def stop(self) -> None:
        with self.lock:
            if self.process:
                if self.current["status"] != "stopping":
                    self.current["status"] = "stopping"
                    self.process.send_signal(signal.SIGTERM)  # load.sh가 멈추고 데이터를 지운다.
                return
        # 터미널에서 실행했거나 이 서버가 강제로 끝나 남은 것
        try:
            done = subprocess.run([*self.command, "stop"], capture_output=True, text=True, timeout=110, stdin=subprocess.DEVNULL)
        except (OSError, subprocess.TimeoutExpired):
            raise Refused(503, "멈추지 못했습니다") from None
        self.outside = (0.0, False)
        if done.returncode:
            raise Refused(503, done.stderr.strip()[-300:] or "멈추지 못했습니다")

    def _running_outside(self) -> bool:
        checked, found = self.outside
        if time.monotonic() - checked > 5 or not checked:
            try:
                found = bool(subprocess.run(
                    ["docker", "ps", "-q", "--filter", f"name=^{self.container}$"], capture_output=True, text=True, timeout=5,
                ).stdout.strip())
            except (OSError, subprocess.TimeoutExpired):
                found = False
            self.outside = (time.monotonic(), found)
        return found

    def state(self) -> bytes:
        outside = not self.process and self._running_outside()
        with self.lock:
            state = {
                "active": bool(self.process), "outside": outside and not self.process, "current": self.current,
                "history": self.history, "limits": {"users": USERS, "seconds": SECONDS},
            }
            return json.dumps(state, ensure_ascii=False).encode()

    def close(self) -> None:
        with self.lock:
            self.closing, process = True, self.process
        if process:
            self.stop()
            process.wait()


class Handler(BaseHTTPRequestHandler):
    runner: Runner
    map: Map
    password: bytes
    guessing = threading.Lock()
    timeout = 10

    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/":
            self.reply(200, "text/html", (HERE / "index.html").read_bytes())
        elif path == "/api/state":
            self.reply(200, "application/json", self.runner.state())
        elif path == "/api/map":
            self.reply(200, "application/json", self.map.get())
        else:
            self.reply(404, "text/plain", b"not found")

    def do_POST(self):
        try:
            body = self.body()
            self.authenticate()
            if self.path == "/api/start":
                self.runner.start(self.number(body, "users", USERS), self.number(body, "seconds", SECONDS))
            elif self.path == "/api/stop":
                self.runner.stop()
            else:
                raise Refused(404, "없는 주소입니다")
            self.reply(200, "application/json", b"{}")
        except Refused as e:
            self.reply(e.status, "application/json", json.dumps({"error": str(e)}, ensure_ascii=False).encode())

    def body(self) -> dict:
        length = self.headers.get("Content-Length", "")
        if not (length.isascii() and length.isdigit() and len(length) < 5 and int(length) <= 1000):
            self.close_connection = True
            raise Refused(400, "요청이 올바르지 않습니다")
        try:
            body = json.loads(self.rfile.read(int(length)))
        except (ValueError, RecursionError):
            body = None
        if not isinstance(body, dict):
            raise Refused(400, "요청이 올바르지 않습니다")
        return body

    def authenticate(self) -> None:
        # 다른 사이트의 페이지는 이 헤더를 붙일 수 없어 사용자 몰래 시작할 수도 없다.
        given = self.headers.get("X-Loadtest-Password", "").encode("latin-1", "replace")
        if hmac.compare_digest(given, self.password):
            return
        # 한 번에 하나씩, 1초를 기다리게 해 대입을 늦춘다.
        if not self.guessing.acquire(blocking=False):
            raise Refused(429, "잠시 뒤에 다시 시도하세요")
        try:
            time.sleep(1)
        finally:
            self.guessing.release()
        raise Refused(401, "비밀번호가 맞지 않습니다")

    @staticmethod
    def number(body: dict, name: str, limits: tuple[int, int]) -> int:
        value = body.get(name)
        if type(value) is not int or not limits[0] <= value <= limits[1]:
            raise Refused(400, f"{name}은(는) {limits[0]}에서 {limits[1]} 사이여야 합니다")
        return value

    def reply(self, code: int, kind: str, body: bytes) -> None:
        self.send_response(code)
        self.send_header("Content-Type", f"{kind}; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'",
        )
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def main() -> int:
    password = os.environ.get("LOADTEST_PASSWORD", "")
    if len(password) < 8 or not password.isascii():
        print("LOADTEST_PASSWORD는 영문, 숫자, 기호로 8자 이상이어야 합니다", file=sys.stderr)
        return 2
    target = os.environ.get("LOADTEST_TARGET", "prod")  # 시험할 때만 바꾼다.
    script = os.environ.get("LOADTEST_SCRIPT") or str(ROOT / "live/deploy/load.sh")
    project = "polyglot-shop" if target == "prod" else "polyglot-shop-dev"
    history = Path(os.environ.get("LOADTEST_HISTORY") or ROOT / "loadtest/history.json")
    Handler.password = password.encode()
    Handler.map = Map(project)
    Handler.runner = Runner([script, target], f"{project}-loadgenerator", history)
    server = ThreadingHTTPServer(
        (os.environ.get("LOADTEST_HOST", "127.0.0.1"), int(os.environ.get("LOADTEST_PORT", "8091"))), Handler
    )
    server.daemon_threads = True
    for signum in (signal.SIGTERM, signal.SIGINT):
        signal.signal(signum, lambda *_: threading.Thread(target=server.shutdown).start())
    server.serve_forever()
    Handler.runner.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
