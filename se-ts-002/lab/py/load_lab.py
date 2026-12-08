# -*- coding: utf-8 -*-
"""SE-TS-002 실습용 부하 발생기 (교육용)
- 목표 RPS(초당 요청 수)에 맞춰 요청을 보내고, 10초마다 그 구간의 결과를 $LOGS_DIRECTORY/load.log 에 남긴다.
  요청 구성: 상품 조회(id 1~50, 요청마다 다른 rid) 2/3, 주문 생성 1/3, 그리고 N건마다 매출 집계 1건
  형식: epoch=초 window_s=구간길이 target_rps=목표 offered=보내야 했던 건수(=sent+skipped)
        sent=실제로 보낸 건수 ok=2xx rejected=4xx exp400=0(이 랩에는 의도한 거절 없음) error=5xx·연결실패 timeout=시간초과
        skipped=대기 중 요청이 상한(150)을 넘어 보내지 못한 건수 inflight=기록 시점에 응답을 기다리는 건수
        avg_s=완료된 요청의 평균 응답 시간
"""
import argparse, json, os, random, sys, threading, time, urllib.error, urllib.request

LOCK = threading.Lock()
ST = dict(sent=0, ok=0, rejected=0, exp400=0, error=0, timeout=0, skipped=0, t=0.0)
INFLIGHT = [0]
TARGET = [0.0]
MAX_INFLIGHT = 150


def bump(k, dt):
    with LOCK:
        ST[k] += 1
        ST["t"] += dt
        INFLIGHT[0] -= 1


def req(url, i, report_every):
    t0 = time.time()
    try:
        if report_every and i % report_every == 0:
            r = urllib.request.Request(url + "/api/v1/report")
        elif i % 3 == 0:
            r = urllib.request.Request(url + "/api/v1/orders", data=json.dumps({"item": i % 50 + 1}).encode(),
                                       method="POST", headers={"Content-Type": "application/json"})
        else:
            r = urllib.request.Request(f"{url}/api/v1/products?id={random.randint(1, 50)}&rid={i}")
        urllib.request.urlopen(r, timeout=10).read()
        bump("ok", time.time() - t0)
    except urllib.error.HTTPError as e:
        bump("rejected" if e.code < 500 else "error", time.time() - t0)
    except TimeoutError:
        bump("timeout", time.time() - t0)
    except Exception as e:
        bump("timeout" if "timed out" in str(e) else "error", time.time() - t0)


def reporter(out):
    last = time.time()
    while True:
        time.sleep(10)
        with LOCK:
            now = time.time()
            s = dict(ST)
            infl = INFLIGHT[0]
            for k in ST:
                ST[k] = 0 if k != "t" else 0.0
        win, last = now - last, now
        done = s["ok"] + s["rejected"] + s["error"] + s["timeout"]
        avg = s["t"] / done if done else 0
        out.write(f"epoch={int(now)} window_s={win:.1f} target_rps={TARGET[0]:g} offered={s['sent'] + s['skipped']} "
                  f"sent={s['sent']} ok={s['ok']} rejected={s['rejected']} exp400={s['exp400']} error={s['error']} timeout={s['timeout']} "
                  f"skipped={s['skipped']} inflight={infl} avg_s={avg:.3f}\n")
        out.flush()


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", default="http://127.0.0.1:8082")
    ap.add_argument("--rps", type=float, default=20)
    ap.add_argument("--report-every", type=int, default=300)
    a = ap.parse_args()
    TARGET[0] = a.rps
    d = os.environ.get("LOGS_DIRECTORY")
    out = open(os.path.join(d.split(":")[0], "load.log"), "a") if d else sys.stdout
    threading.Thread(target=reporter, args=(out,), daemon=True).start()
    t0 = time.time()
    i = 0
    while True:
        i += 1
        with LOCK:
            room = INFLIGHT[0] < MAX_INFLIGHT
            if room:
                ST["sent"] += 1
                INFLIGHT[0] += 1
            else:
                ST["skipped"] += 1
        if room:
            threading.Thread(target=req, args=(a.url, i, a.report_every), daemon=True).start()
        delay = t0 + i / a.rps - time.time()
        if delay > 0:
            time.sleep(delay)
