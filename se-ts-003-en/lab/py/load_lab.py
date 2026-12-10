# -*- coding: utf-8 -*-
"""SE-TS-003 lab load generator (training only)
- Sends requests at the target RPS and logs each 10 s window to $LOGS_DIRECTORY/load.log.
  request mix: create order 3/5, product lookup 2/5
  format: epoch=SECONDS window_s=WINDOW target_rps=TARGET offered=DUE sent=SENT ok=2xx error=OTHER timeout=TIMEOUTS
          skipped=NOT SENT (over 300 pending) inflight=WAITING p50_s p95_s p99_s max_s slow1s=FINISHED OVER 1 s
          (response times of requests that finished in the window, seconds)
"""
import argparse, json, os, random, sys, threading, time, urllib.error, urllib.request

LOCK = threading.Lock()
ST = dict(sent=0, ok=0, error=0, timeout=0, skipped=0)
LAT = []
INFLIGHT = [0]
TARGET = [0.0]
MAX_INFLIGHT = 300


def done(k, dt):
    with LOCK:
        ST[k] += 1
        LAT.append(dt)
        INFLIGHT[0] -= 1


def req(url, i):
    t0 = time.time()
    try:
        if i % 5 < 3:
            r = urllib.request.Request(url + "/api/v1/orders", data=json.dumps({"item": i % 50 + 1}).encode(),
                                       method="POST", headers={"Content-Type": "application/json"})
        else:
            r = urllib.request.Request(f"{url}/api/v1/products?id={random.randint(1, 5000)}")
        urllib.request.urlopen(r, timeout=20).read()
        done("ok", time.time() - t0)
    except urllib.error.HTTPError:
        done("error", time.time() - t0)
    except Exception as e:
        done("timeout" if "timed out" in str(e) else "error", time.time() - t0)


def pct(v, p):
    if not v:
        return 0.0
    return v[min(len(v) - 1, int(len(v) * p))]


def reporter(out):
    last = time.time()
    while True:
        time.sleep(10)
        with LOCK:
            now = time.time()
            s = dict(ST); lat = sorted(LAT); infl = INFLIGHT[0]
            for k in ST:
                ST[k] = 0
            LAT.clear()
        win, last = now - last, now
        out.write(f"epoch={int(now)} window_s={win:.1f} target_rps={TARGET[0]:g} offered={s['sent'] + s['skipped']} "
                  f"sent={s['sent']} ok={s['ok']} error={s['error']} timeout={s['timeout']} skipped={s['skipped']} inflight={infl} "
                  f"p50_s={pct(lat, .5):.3f} p95_s={pct(lat, .95):.3f} p99_s={pct(lat, .99):.3f} "
                  f"max_s={(lat[-1] if lat else 0):.3f} slow1s={sum(1 for x in lat if x > 1.0)}\n")
        out.flush()


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", default="http://127.0.0.1:8083")
    ap.add_argument("--rps", type=float, default=20)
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
            threading.Thread(target=req, args=(a.url, i), daemon=True).start()
        delay = t0 + i / a.rps - time.time()
        if delay > 0:
            time.sleep(delay)
