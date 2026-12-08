# -*- coding: utf-8 -*-
"""SE-TS-002 실습용 정산 내보내기 배치 (교육용)
- 매 회차 EXPORT_MB 만큼의 데이터를 처리한다.
  --mode full   : 전부 한 번에 메모리에 올려 처리 (최대 사용량 ≈ EXPORT_MB)
  --mode stream : CHUNK_MB 단위로 나눠 처리하고 바로 버림 (최대 사용량 ≈ CHUNK_MB)
- 회차마다 $LOGS_DIRECTORY/batch.log 에 시작·끝을 남긴다.
  형식: epoch=초 event=start|end mode=… export_mb=… chunk_mb=… peak_mb=… run_seconds=… status=ok
"""
import argparse, os, resource, sys, time

MB = 1024 * 1024


def log(out, **kw):
    out.write("epoch=%d " % int(time.time()) + " ".join(f"{k}={v}" for k, v in kw.items()) + "\n")
    out.flush()


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=["full", "stream"], default="stream")
    ap.add_argument("--export-mb", type=int, default=960)
    ap.add_argument("--chunk-mb", type=int, default=64)
    ap.add_argument("--hold-s", type=float, default=20)
    ap.add_argument("--pause-s", type=float, default=10)
    a = ap.parse_args()
    d = os.environ.get("LOGS_DIRECTORY")
    out = open(os.path.join(d.split(":")[0], "batch.log"), "a") if d else sys.stdout
    run = 0
    while True:
        run += 1
        t0 = time.time()
        log(out, event="start", run=run, mode=a.mode, export_mb=a.export_mb, chunk_mb=a.chunk_mb)
        peak = 0
        if a.mode == "full":
            parts = [b"\x01" * MB for _ in range(a.export_mb)]   # 전부 메모리에 올림
            peak = len(parts)
            time.sleep(a.hold_s)                                  # 정렬·변환하는 동안 들고 있음
            del parts
        else:
            left, step = a.export_mb, max(1, a.chunk_mb)
            per = a.hold_s / max(1, -(-a.export_mb // step))
            while left > 0:
                n = min(step, left)
                part = b"\x01" * (n * MB)
                peak = max(peak, n)
                time.sleep(per)
                del part
                left -= n
        rss_peak = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss // 1024
        log(out, event="end", run=run, mode=a.mode, export_mb=a.export_mb, chunk_mb=a.chunk_mb,
            peak_mb=peak, maxrss_mb=rss_peak, run_seconds="%.1f" % (time.time() - t0), status="ok")
        time.sleep(a.pause_s)
