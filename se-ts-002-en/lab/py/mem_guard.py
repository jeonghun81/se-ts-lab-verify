# -*- coding: utf-8 -*-
"""SE-TS-002 lab memory guard script (training only)
Imitates an ops team tool that 'restarts the order API when memory usage is high'.
- Reads /proc/meminfo every 5 s and computes usage.
  --metric free      : (MemTotal - MemFree) / MemTotal       (counts the page cache as 'used')
  --metric available : (MemTotal - MemAvailable) / MemTotal  (leaves out cache that can be reclaimed)
- Over --limit (%) twice in a row: restarts the order API, then waits 60 s before any new restart.
- log: $LOGS_DIRECTORY/guard.log
  format: epoch=SECONDS metric=… used_pct=… limit=… action=none|restart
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
