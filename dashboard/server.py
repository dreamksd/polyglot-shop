#!/usr/bin/env python3
"""진행 대시보드 서버. 이 컴퓨터에서만 접속할 수 있고 읽기 전용이다."""
import json
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import board

PORT = int(os.environ.get("DASHBOARD_PORT", "8090"))


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        path = self.path.split("?")[0]
        try:
            if path == "/":
                self.reply(200, "text/html", (board.HERE / "index.html").read_bytes())
            elif path == "/api/state":
                body = json.dumps(board.snapshot(), ensure_ascii=False).encode()
                self.reply(200, "application/json", body)
            else:
                self.reply(404, "text/plain", b"not found")
        except (OSError, ValueError) as e:
            self.reply(500, "text/plain", str(e).encode())

    def reply(self, code, kind, body):
        self.send_response(code)
        self.send_header("Content-Type", f"{kind}; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    print(f"http://127.0.0.1:{PORT}", flush=True)
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
