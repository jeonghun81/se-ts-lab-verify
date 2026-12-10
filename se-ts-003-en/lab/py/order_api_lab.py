# -*- coding: utf-8 -*-
"""SE-TS-003 lab order API (training only, never use in production)
- One process handles requests in threads (ThreadingHTTPServer).
- GET  /api/v1/products?id=N : product lookup from the in-memory product index (touches index pages)
- POST /api/v1/orders        : create order. Appends one record to the order journal and calls fsync
                               (the order must survive a crash), then writes audit lines
- --data-dir DIR    : order journal and audit log location (the data volume)
- --audit-mode MODE : batch (audit lines buffered, one fsync per second, default)
                      sync  (fsync after every audit line: 20 per order)
                      off   (no audit log)
- --index-mb N      : size of the in-memory product index (working set)
- access log: $LOGS_DIRECTORY/access.log
  format: TIME METHOD PATH STATUS SECONDS
  lines starting with '#' are start records (pid, data dir, audit mode, index size)
"""
import argparse, json, os, random, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit, parse_qs

MB = 1024 * 1024
PAGE = 4096
CFG = {}
LOG = sys.stdout
LOGLOCK = threading.Lock()
JLOCK = threading.Lock()
ALOCK = threading.Lock()
INDEX = bytearray(0)
TOUCH = 64            # index pages touched per request
AUDIT_LINES = int(os.environ.get("AUDIT_LINES", "20"))
FD = {}


def touch_index(seed):
    n = len(INDEX) // PAGE
    if n == 0:
        return 0
    r = random.Random(seed)
    s = 0
    for _ in range(TOUCH):
        i = r.randrange(n) * PAGE
        INDEX[i] = (INDEX[i] + 1) & 0xFF
        s += INDEX[i]
    return s


def audit_flusher():
    while True:
        time.sleep(1.0)
        with ALOCK:
            fd = FD.get("audit")
            if fd is not None:
                os.fsync(fd)


class H(BaseHTTPRequestHandler):
    timeout = 30
    protocol_version = "HTTP/1.0"

    def handle(self):
        try:
            super().handle()
        except (BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, *a):
        pass

    def _send(self, code, body):
        b = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        try:
            self.wfile.write(b)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _log(self, code, t0):
        with LOGLOCK:
            LOG.write(f"{time.strftime('%H:%M:%S')} {self.command} {urlsplit(self.path).path} {code} "
                      f"{time.perf_counter() - t0:.4f}\n")
            LOG.flush()

    def do_GET(self):
        t0 = time.perf_counter()
        u = urlsplit(self.path)
        if u.path == "/api/v1/products":
            pid = (parse_qs(u.query).get("id") or ["1"])[0]
            touch_index(pid + str(t0))
            self._send(200, {"id": pid})
            self._log(200, t0)
        elif u.path == "/healthz":
            self._send(200, {"ok": True})
        else:
            self._send(404, {"error": "not found"})
            self._log(404, t0)

    def do_POST(self):
        t0 = time.perf_counter()
        n = int(self.headers.get("Content-Length", 0) or 0)
        body = self.rfile.read(n)
        if urlsplit(self.path).path != "/api/v1/orders":
            self._send(404, {"error": "not found"})
            self._log(404, t0)
            return
        touch_index(str(t0))
        rec = json.dumps({"ts": time.time(), "order": body.decode(errors="replace")[:200], "pad": "x" * 200}) + "\n"
        try:
            with JLOCK:
                os.write(FD["journal"], rec.encode())
            os.fsync(FD["journal"])          # durable order: must survive a crash
            mode = CFG["audit_mode"]
            if mode != "off":
                for k in range(AUDIT_LINES):
                    line = f"{time.time():.6f} audit order step={k} actor=order-api result=ok\n".encode()
                    with ALOCK:
                        os.write(FD["audit"], line)
                    if mode == "sync":
                        os.fsync(FD["audit"])
        except OSError as e:
            self._send(503, {"error": str(e)})
            self._log(503, t0)
            return
        self._send(201, {"order": "created"})
        self._log(201, t0)


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8083)
    ap.add_argument("--data-dir", required=True)
    ap.add_argument("--audit-mode", choices=["batch", "sync", "off"], default="batch")
    ap.add_argument("--index-mb", type=int, default=300)
    a = ap.parse_args()
    CFG.update(audit_mode=a.audit_mode)
    d = os.environ.get("LOGS_DIRECTORY")
    if d:
        LOG = open(os.path.join(d.split(":")[0], "access.log"), "a", encoding="utf-8")
    FD["journal"] = os.open(os.path.join(a.data_dir, "orders.journal"), os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o640)
    if a.audit_mode != "off":
        FD["audit"] = os.open(os.path.join(a.data_dir, "audit.log"), os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o640)
        if a.audit_mode == "batch":
            threading.Thread(target=audit_flusher, daemon=True).start()
    INDEX = bytearray(a.index_mb * MB)       # load the product index into memory
    for i in range(0, len(INDEX), PAGE):
        INDEX[i] = 1
    LOG.write(f"# start pid={os.getpid()} data_dir={a.data_dir} audit_mode={a.audit_mode} index_mb={a.index_mb}\n")
    LOG.flush()
    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer.request_queue_size = 256
    ThreadingHTTPServer((a.host, a.port), H).serve_forever()
