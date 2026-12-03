#!/usr/bin/env python3
"""桩 license-agent —— 让「新增工作节点」这一步能过。

背景：LicenseNodeQuotaService.allocate() 在配额校验通过后会发
      POST {YIYI_LICENSE_AGENT_URL}/v1/node-allocations，
      非 2xx 会抛 IllegalArgumentException。
      本桩把所有请求记到 stdout 并一律回 200。

用法：python3 agent.py [端口，默认 18088]
日志：docker logs yiyi-license-agent
"""
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def _log(self, body: bytes) -> None:
        print("AGENT " + json.dumps({
            "method": self.command,
            "path": self.path,
            "client": self.headers.get("X-YiYi-License-Client"),
            "body": body.decode("utf-8", "replace")[:400],
        }, ensure_ascii=False), flush=True)

    def _reply(self, code: int, payload: bytes) -> None:
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n) if n else b""
        self._log(body)
        self._reply(200, b'{"status":"ok"}')

    def do_GET(self):
        self._log(b"")
        self._reply(200, b'{"status":"ok"}')

    def log_message(self, *args):   # 静音默认访问日志，避免刷屏
        pass


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 18088
    print(f"license-agent stub listening on 0.0.0.0:{port}", flush=True)
    ThreadingHTTPServer(("0.0.0.0", port), Handler).serve_forever()
