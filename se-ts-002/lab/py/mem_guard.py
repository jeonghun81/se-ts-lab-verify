# -*- coding: utf-8 -*-
"""SE-TS-002 실습용 메모리 감시 스크립트 (교육용)
운영팀이 만든 '메모리 사용률이 높으면 주문 API를 재시작'하는 감시 도구를 흉내 낸다.
- 5초마다 /proc/meminfo 를 읽어 사용률을 계산한다.
  --metric free      : (MemTotal - MemFree) / MemTotal       (페이지 캐시까지 '사용'으로 셈)
  --metric available : (MemTotal - MemAvailable) / MemTotal  (돌려받을 수 있는 캐시는 뺌)
- 연속 2번 --limit(%)을 넘으면 주문 API를 재시작하고 60초 동안은 다시 재시작하지 않는다.
- 기록: $LOGS_DIRECTORY/guard.log
  형식: epoch=초 metric=… used_pct=… limit=… action=none|restart
"""
import argparse, os, subprocess, sys, time


def meminfo():
    m = {}
    with open("/proc/meminfo") as f:
        for line in f:
            k, v = line.split(":", 1)
            m[k] = int(v.split()[0])
    return m


def used_pct(metric, m):
    other = m["MemFree"] if metric == "free" else m["MemAvailable"]
    return 100.0 * (m["MemTotal"] - other) / m["MemTotal"]


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--metric", choices=["free", "available"], default="available")
    ap.add_argument("--limit", type=float, default=85)
    ap.add_argument("--unit", default="se-ts-002-api.service")
    a = ap.parse_args()
    d = os.environ.get("LOGS_DIRECTORY")
    out = open(os.path.join(d.split(":")[0], "guard.log"), "a") if d else sys.stdout
    over, quiet_until = 0, 0
    while True:
        p = used_pct(a.metric, meminfo())
        over = over + 1 if p > a.limit else 0
        act = "none"
        if over >= 2 and time.time() >= quiet_until:
            subprocess.run(["systemctl", "restart", a.unit], check=False)
            act, over, quiet_until = "restart", 0, time.time() + 60
        out.write(f"epoch={int(time.time())} metric={a.metric} used_pct={p:.1f} limit={a.limit:g} action={act}\n")
        out.flush()
        time.sleep(5)
