# -*- coding: utf-8 -*-
"""SE-TS-002 실습용 주문 API (교육용, 운영 사용 금지)
- 프로세스 하나 안에서 스레드로 요청을 처리한다 (ThreadingHTTPServer).
- GET  /api/v1/products?id=N&rid=R : 상품 조회. 응답 캐시를 쓴다 (항목당 약 100KB)
    --cache-key product : 상품 번호로 캐시 (상품 50개 → 캐시 50개)
    --cache-key url     : 요청 주소 전체로 캐시 (rid가 매번 달라 항목이 계속 늘어남)
    --cache-max N       : 캐시 항목 상한. 0이면 상한 없음. 넘으면 가장 오래된 항목부터 버림
- GET  /api/v1/report   : 매출 집계. 처리하는 동안 약 64MB를 잠깐 쓴다
- POST /api/v1/orders   : 주문 생성
- --catalog v1|v2       : 시작할 때 상품 카탈로그를 메모리에 올림 (v1 약 60MB, v2 약 200MB)
- 접근 로그: $LOGS_DIRECTORY/access.log
  형식: 시각 메서드 경로 상태 처리시간(초) 캐시항목수
"""
import argparse, collections, json, os, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit, parse_qs

MB = 1024 * 1024
ENTRY = 100 * 1024
CATALOG_MB = {"v1": 60, "v2": 200}
REPORT_MB = 64
CACHE = collections.OrderedDict()
CLOCK = threading.Lock()
CFG = {}
LOG = sys.stdout
LOGLOCK = threading.Lock()


def filled(n):
    # 실제로 메모리를 쓰도록 모든 바이트를 채운 객체를 만든다
    return b"\x01" * n


class H(BaseHTTPRequestHandler):
    timeout = 10
    protocol_version = "HTTP/1.0"

    def handle(self):
        try:
            super().handle()
        except (BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, *a):
        pass

    def _send(self, code, body):
        b = json.dumps(body, ensure_ascii=False).encode()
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
                      f"{time.perf_counter() - t0:.4f} {len(CACHE)}\n")
            LOG.flush()

    def do_GET(self):
        t0 = time.perf_counter()
        u = urlsplit(self.path)
        if u.path == "/api/v1/products":
            q = parse_qs(u.query)
            pid = (q.get("id") or ["1"])[0]
            key = self.path if CFG["cache_key"] == "url" else pid
            with CLOCK:
                hit = key in CACHE
                if hit:
                    CACHE.move_to_end(key)
                else:
                    CACHE[key] = filled(ENTRY)
                    m = CFG["cache_max"]
                    while m > 0 and len(CACHE) > m:
                        CACHE.popitem(last=False)
            self._send(200, {"id": pid, "cache": "hit" if hit else "miss"})
            self._log(200, t0)
        elif u.path == "/api/v1/report":
            work = filled(REPORT_MB * MB)
            time.sleep(0.3)
            total = len(work)
            del work
            self._send(200, {"report": "ok", "rows": total // 1024})
            self._log(200, t0)
        elif u.path == "/healthz":
            self._send(200, {"ok": True})
        else:
            self._send(404, {"error": "not found"})
            self._log(404, t0)

    def do_POST(self):
        t0 = time.perf_counter()
        n = int(self.headers.get("Content-Length", 0) or 0)
        self.rfile.read(n)
        if urlsplit(self.path).path == "/api/v1/orders":
            self._send(201, {"order": "created"})
            self._log(201, t0)
        else:
            self._send(404, {"error": "not found"})
            self._log(404, t0)


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8082)
    ap.add_argument("--cache-key", choices=["product", "url"], default="product")
    ap.add_argument("--cache-max", type=int, default=500)
    ap.add_argument("--catalog", choices=list(CATALOG_MB), default="v1")
    a = ap.parse_args()
    CFG.update(cache_key=a.cache_key, cache_max=max(0, a.cache_max))
    d = os.environ.get("LOGS_DIRECTORY")
    if d:
        LOG = open(os.path.join(d.split(":")[0], "access.log"), "a", encoding="utf-8")
    catalog = filled(CATALOG_MB[a.catalog] * MB)   # 상품 카탈로그를 메모리에 올림
    LOG.write(f"# start pid={os.getpid()} catalog={a.catalog}({len(catalog) // MB}MB) "
              f"cache_key={a.cache_key} cache_max={a.cache_max}\n")
    LOG.flush()
    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer.request_queue_size = 128
    ThreadingHTTPServer((a.host, a.port), H).serve_forever()
