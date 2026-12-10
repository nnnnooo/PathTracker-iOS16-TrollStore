#!/usr/bin/env python3
"""漫迹16 性能日志接收端（仅配合 DEBUG 测试包使用）。

用法：
    python3 scripts/perf_log_server.py            # 默认 0.0.0.0:8787
    PORT=9000 python3 scripts/perf_log_server.py

App 里的 `DebugPerfLogUploader` 会把每条性能事件 + 每 10 秒一次的快照
POST 到 http://<本机局域网IP>:8787/wtperf，本脚本把它们追加写入
/tmp/wt16_perf.log，同时打印到终端。

这样排查性能问题时不用再「App 里手动导出日志 → 复制 → 粘贴」，
直接 `tail -f /tmp/wt16_perf.log` 就能看到设备上发生了什么。
"""
import os
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("PORT", "8787"))
LOG_PATH = os.environ.get("LOG_PATH", "/tmp/wt16_perf.log")


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length).decode("utf-8", "replace") if length else ""
        if body.strip():
            with open(LOG_PATH, "a", encoding="utf-8") as f:
                f.write(body.rstrip("\n") + "\n")
            sys.stdout.write(body.rstrip("\n") + "\n")
            sys.stdout.flush()
        self.send_response(200)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"ok")

    def do_GET(self):
        # 方便用浏览器/curl 确认服务活着
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.end_headers()
        self.wfile.write("wt16 perf log server alive\n".encode())

    def log_message(self, fmt, *args):  # 静音访问日志
        pass


def main():
    with open(LOG_PATH, "a", encoding="utf-8") as f:
        f.write("\n===== server start %s =====\n" % time.strftime("%Y-%m-%d %H:%M:%S"))
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print("wt16 perf log server on 0.0.0.0:%d -> %s" % (PORT, LOG_PATH), flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
