#!/usr/bin/env bash
# =============================================================================
# SE-TS-002 lab "Out of Memory: A Process Keeps Restarting"
#
#   sudo bash lab.sh setup        # install packages and the lab app (after a conflict check)
#   sudo bash lab.sh start 1      # start the lab 1 incident (runs setup first if needed)
#   sudo bash lab.sh check 1      # self-check: is the fix right? (exit 0 solved, 1 not yet, 2 usage error)
#   sudo bash lab.sh reset        # stop lab services, restore the normal config (keeps the install)
#   sudo bash lab.sh status       # current state
#   sudo bash lab.sh cleanup      # remove only the files and services this lab created (packages stay)
#
# OS     : Rocky Linux 10 (RHEL family, reference) / Ubuntu 26.04 LTS (Debian family)
# Caution: run on a dedicated lab VM only. Take a VM snapshot before you start.
#          Restoring the snapshot is the only way to get the VM fully back to its earlier state.
#          cleanup removes only lab assets; installed or upgraded packages stay.
#          The app listens on 127.0.0.1:8082 only and firewall settings are not changed.
# Version: en-0.1 (2026-12-09). Reference: Rocky Linux 10.3, 4 vCPU, 4 GB RAM. Acceptance results: see Evidence
#          Ubuntu 26.04 support is still being verified
# =============================================================================
set -euo pipefail

LAB_ID="SE-TS-002"
LAB_VERSION="en-0.1"
APP_DIR=/opt/se-ts-lab-002
ETC_DIR=/etc/se-ts-lab-002
STATE_DIR=/var/lib/se-ts-lab-002
UNIT_DIR=/etc/systemd/system
SLICE=se_ts_002.slice
UNITS=(se-ts-002-api se-ts-002-load se-ts-002-batch se-ts-002-guard se-ts-002-backup)
# per-service log (/var/log/NAME) and state (/var/lib/NAME) directory names
LOGNAMES=(se-ts-002-api se-ts-002-load se-ts-002-batch se-ts-002-guard se-ts-002-backup)
API_LOG=/var/log/se-ts-002-api/access.log
LOAD_LOG=/var/log/se-ts-002-load/load.log
BATCH_LOG=/var/log/se-ts-002-batch/batch.log
GUARD_LOG=/var/log/se-ts-002-guard/guard.log
BACKUP_LOG=/var/log/se-ts-002-backup/backup.log
MARK=".se-ts-lab-002-owned"
LOG_ROOT=/var/log
LIB_ROOT=/var/lib
PKG_REC_DIR=/root
CG_ROOT=/sys/fs/cgroup
MEMINFO=/proc/meminfo
PORT=8082
BASE_URL="http://127.0.0.1:${PORT}"
LAB_TAG="SE-TS-002 lab"
API_DROPIN_DIR="$UNIT_DIR/se-ts-002-api.service.d"
BATCH_DROPIN_DIR="$UNIT_DIR/se-ts-002-batch.service.d"
API_DROPIN="$API_DROPIN_DIR/40-memory.conf"
BATCH_DROPIN="$BATCH_DROPIN_DIR/40-protect.conf"
SLICE_MAX_BYTES=1073741824          # se_ts_002.slice MemoryMax=1G (plays the 'server memory' in the labs)
API_MAX_DEFAULT=256M
LOAD_ARGS_STD="--rps 20 --report-every 300"
MIN_MEM_KB=3400000                  # lower bound for a 4 GB VM (the kernel sees about 3.6 to 3.8 GiB)
# drop-ins created by systemctl set-property (runtime / persistent)
CTRL_DIRS=(/run/systemd/system.control /etc/systemd/system.control)
# lab units that set-property may touch
PROP_UNITS=(se-ts-002-api.service se-ts-002-batch.service "$SLICE")
# places a unit file can live (the same name in any of them is a conflict)
UNIT_PATHS=(/etc/systemd/system /run/systemd/system /etc/systemd/system.control /run/systemd/system.control /run/systemd/transient /usr/lib/systemd/system /lib/systemd/system /usr/local/lib/systemd/system)

c_red() { printf '\033[31m%s\033[0m\n' "$*"; }
c_grn() { printf '\033[32m%s\033[0m\n' "$*"; }
c_ylw() { printf '\033[33m%s\033[0m\n' "$*"; }
info()  { printf '[lab] %s\n' "$*"; }
die()   { c_red "[lab] $*"; exit 2; }

need_root() { [[ $EUID -eq 0 ]] || die "root is required: sudo bash $0 $*"; }
installed() { [[ -f $STATE_DIR/installed && -f $STATE_DIR/$MARK ]]; }
all_unit_files() { local u; for u in "${UNITS[@]}"; do echo "$u.service"; done; echo "$SLICE"; }

# ---------------------------------------------------------------- OS detection
detect_os() {
  [[ -r /etc/os-release ]] || die "/etc/os-release is missing. This OS is not supported."
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_PRETTY="${PRETTY_NAME:-$ID}"
  case " ${ID:-} ${ID_LIKE:-} " in
    *" rhel "*|*" rocky "*|*" fedora "*|*" centos "*|*" almalinux "*) OS_FAMILY=rhel ;;
    *" debian "*|*" ubuntu "*) OS_FAMILY=debian ;;
    *) die "This OS is not supported: ${OS_PRETTY}" ;;
  esac
  case "${ID}:${VERSION_ID:-}" in
    rocky:10*|ubuntu:26.04*) OS_TARGET=yes ;;   # only says the version is a target, not that it passed acceptance
    *) OS_TARGET=no ;;
  esac
  command -v systemctl >/dev/null || die "systemd is required."
}

pkg_snapshot() {
  if [[ $OS_FAMILY == rhel ]]; then rpm -qa --qf '%{NAME} %{VERSION}-%{RELEASE}.%{ARCH}\n' | sort -u
  else dpkg-query -W -f='${db:Status-Abbrev} ${Package} ${Version}\n' | awk '$1=="ii"{print $2, $3}' | sort -u; fi
}

# ---------------------------------------------------------------- asset list (manifest)
manifest_add() { mkdir -p "$STATE_DIR"; echo "$1 $2" >> "$STATE_DIR/manifest"; }
manifest_once() { grep -qx "$1 $2" "$STATE_DIR/manifest" 2>/dev/null || manifest_add "$1" "$2"; }

port_in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; }
exists() { [[ -e $1 || -L $1 ]]; }   # a broken symlink also counts as "exists"

# made by the lab? a regular file (not a symlink) with the lab tag
lab_owned_file() { [[ -f $1 && ! -L $1 ]] && grep -q "$LAB_TAG" "$1" 2>/dev/null; }
# made by systemctl set-property on a lab unit? regular file, set-property header, only memory/CPU settings
setprop_file() {
  [[ -f $1 && ! -L $1 ]] || return 1
  grep -q 'set-property' "$1" 2>/dev/null || return 1
  ! grep -vE '^[[:space:]]*(#.*)?$|^\[(Service|Slice)\]$|^(Memory[A-Za-z]*|CPUQuota|CPUWeight|TasksMax)=' "$1" | grep -q .
}

# memory usage and limit checks (separate functions for unit tests) -----------
# systemd form (256M, 1G, 268435456, infinity) or cgroup form (max) to bytes. Empty if unknown
to_bytes() {
  awk -v v="$1" 'BEGIN{
    if (v=="infinity" || v=="max") { print "max"; exit }
    if (v !~ /^[0-9]+(\.[0-9]+)?[KMGT]?$/) exit
    n=v+0; u=substr(v, length(v), 1)
    if (u=="K") n*=1024; else if (u=="M") n*=1048576; else if (u=="G") n*=1073741824; else if (u=="T") n*=1099511627776
    printf "%.0f\n", n }'
}
# is the limit a finite value (not 'no limit')
finite_limit() { local b; b=$(to_bytes "$1"); [[ -n $b && $b != max && $b -gt 0 ]]; }

# anon byte samples every 10 s (space separated): OK if the last two 30 s windows both grew less than limit_mb
# output: "OK text" / "NG text" / "WAIT text" (not enough samples)
judge_growth() {
  awk -v s="$1" -v lim="${2:-6}" 'BEGIN{
    n=split(s, a, " ")
    if (n < 7) { printf "WAIT %d samples (7 needed)\n", n; exit }
    g1=(a[n-3]-a[n-6])/1048576; g2=(a[n]-a[n-3])/1048576
    rate=(a[n]-a[1])/1048576/((n-1)*10)
    msg=sprintf("last 30 s +%.1fMB, 30 s before +%.1fMB (overall average %.2fMB/s, limit under %gMB per 30 s)", g2, g1, rate, lim)
    if (g1 < lim && g2 < lim) print "OK " msg; else print "NG " msg }'
}

# one batch log line (event=end): status=ok, export_mb unchanged, peak_mb <= cap
judge_batch_line() {
  awk -v line="$1" -v want_mb="${2:-960}" -v max_peak="${3:-256}" 'BEGIN{
    n=split(line, f, " "); for(i=1;i<=n;i++){ split(f[i], kv, "="); v[kv[1]]=kv[2] }
    if (!("event" in v) || v["event"]!="end" || !("peak_mb" in v) || !("status" in v) || !("export_mb" in v)) { print "NG batch log line has the wrong format"; exit }
    msg=sprintf("mode=%s exported %sMB, largest load at once %sMB, %ss, status=%s", v["mode"], v["export_mb"], v["peak_mb"], v["run_seconds"], v["status"])
    why=""
    if (v["status"]!="ok") why=why " did not finish normally"
    if (v["export_mb"]+0 != want_mb+0) why=why " export size differs from the lab value (" want_mb "MB)"
    if (v["peak_mb"]+0 > max_peak+0) why=why " loads too much at once (over " max_peak "MB)"
    if (why=="") print "OK " msg; else print "NG " msg " →" why }'
}

# from the guard log: restarts and highest usage since a given time
guard_summary() {
  awk -v t="$2" -F'[= ]' '$1=="epoch" && $2>t { for(i=1;i<=NF;i++){ if($i=="used_pct" && $(i+1)>m) m=$(i+1); if($i=="action" && $(i+1)=="restart") r++ } }
    END{ printf "%d %.1f\n", r+0, m+0 }' "$1" 2>/dev/null || echo "0 0.0"
}

# ---------------------------------------------------------------- ownership checks
lab_paths_report() {   # print lab paths not owned by the lab (prints nothing if all are)
  local p f d
  for p in "$APP_DIR" "$ETC_DIR" "$STATE_DIR"; do
    if [[ -L $p ]] || { exists "$p" && [[ ! -f $p/$MARK ]]; }; then echo "path not owned by the lab: $p"; fi
  done
  while read -r f; do
    if exists "$UNIT_DIR/$f" && ! lab_owned_file "$UNIT_DIR/$f"; then echo "unit file not owned by the lab: $UNIT_DIR/$f"; fi
  done < <(all_unit_files)
  for d in "$API_DROPIN_DIR" "$BATCH_DROPIN_DIR"; do
    if [[ -L $d ]] || { exists "$d" && [[ ! -d $d ]]; }; then echo "drop-in directory is not a plain directory: $d"; fi
  done
  for f in "$API_DROPIN" "$BATCH_DROPIN"; do
    if exists "$f" && ! lab_owned_file "$f"; then echo "drop-in without the lab tag, or a link: $f"; fi
  done
}

# before start/reset: are the lab paths still owned by the lab? If not, stop without changing anything
assert_lab_owned() {
  local r
  r=$(lab_paths_report)
  [[ -z $r ]] || { while read -r l; do c_red "  $l"; done <<< "$r"; die "Files not created by the lab are in lab paths, so nothing was changed. Check the files above."; }
}

preflight() {
  # never overwrite or delete existing things. Stop if any same-named asset was not created by the lab
  local p f d n bad=0 extra
  for p in "$APP_DIR" "$ETC_DIR" "$STATE_DIR"; do
    if [[ -L $p ]]; then c_red "  path is a symlink: $p"; bad=1
    elif exists "$p" && [[ ! -f $p/$MARK ]]; then c_red "  path already exists: $p (not created by this lab)"; bad=1; fi
  done
  while read -r f; do
    for d in "${UNIT_PATHS[@]}"; do
      if exists "$d/$f"; then
        if [[ $d == "$UNIT_DIR" ]] && lab_owned_file "$d/$f"; then :
        else c_red "  unit file already exists: $d/$f"; bad=1; fi
      fi
      if exists "$d/$f.d"; then
        # conflict unless it is a lab drop-in directory holding only lab drop-ins
        extra=1
        if [[ $d == "$UNIT_DIR" && -d $d/$f.d && ! -L $d/$f.d ]]; then
          case "$f" in
            se-ts-002-api.service)   [[ -z $(find "$d/$f.d" -mindepth 1 ! -path "$API_DROPIN" 2>/dev/null) ]] && { ! exists "$API_DROPIN" || lab_owned_file "$API_DROPIN"; } && extra=0 ;;
            se-ts-002-batch.service) [[ -z $(find "$d/$f.d" -mindepth 1 ! -path "$BATCH_DROPIN" 2>/dev/null) ]] && { ! exists "$BATCH_DROPIN" || lab_owned_file "$BATCH_DROPIN"; } && extra=0 ;;
          esac
        fi
        [[ $extra -eq 0 ]] || { c_red "  drop-in config already exists: $d/$f.d"; bad=1; }
      fi
    done
    if systemctl cat "$f" >/dev/null 2>&1 && ! exists "$UNIT_DIR/$f"; then
      c_red "  a unit with the same name exists elsewhere: $f"; bad=1
    fi
  done < <(all_unit_files)
  for n in "${LOGNAMES[@]}"; do
    for p in "$LOG_ROOT/$n" "$LIB_ROOT/$n" "$LOG_ROOT/private/$n" "$LIB_ROOT/private/$n"; do
      if exists "$p" && ! grep -qx "logname $n" "$STATE_DIR/manifest" 2>/dev/null; then
        c_red "  log or state path already exists: $p"; bad=1
      fi
    done
  done
  if port_in_use && ! systemctl is-active --quiet se-ts-002-api 2>/dev/null; then
    c_red "  another program is using 127.0.0.1:$PORT"; bad=1
  fi
  [[ $bad -eq 0 ]] || die "Conflicts found, so nothing was installed or changed. Run this on a dedicated lab VM."
}

# ---------------------------------------------------------------- install
install_packages() {
  info "installing packages (${OS_PRETTY})"
  if [[ $OS_FAMILY == rhel ]]; then
    dnf -y install sysstat curl python3 procps-ng >/dev/null
  else
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq sysstat curl python3 procps >/dev/null
  fi
}

write_app() {
  mkdir -p "$APP_DIR"; touch "$APP_DIR/$MARK"
  cat > "$APP_DIR/order_api_lab.py" <<'PYEOF'
# -*- coding: utf-8 -*-
"""SE-TS-002 lab order API (training only, never use in production)
- One process handles requests in threads (ThreadingHTTPServer).
- GET  /api/v1/products?id=N&rid=R : product lookup. Uses a response cache (about 100KB per entry)
    --cache-key product : cache by product ID (50 products = 50 entries)
    --cache-key url     : cache by the full request URL (rid changes every time, so entries keep growing)
    --cache-max N       : max cache entries. 0 means no limit. Over the limit, the oldest entries go first
- GET  /api/v1/report   : sales report. Briefly uses about 64MB while it runs
- POST /api/v1/orders   : create order
- --catalog v1|v2       : loads the product catalog into memory at startup (v1 about 60MB, v2 about 200MB)
- access log: $LOGS_DIRECTORY/access.log
  format: TIME METHOD PATH STATUS SECONDS CACHE_ENTRIES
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
    # fill every byte so the memory is really used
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
    catalog = filled(CATALOG_MB[a.catalog] * MB)   # load the product catalog into memory
    LOG.write(f"# start pid={os.getpid()} catalog={a.catalog}({len(catalog) // MB}MB) "
              f"cache_key={a.cache_key} cache_max={a.cache_max}\n")
    LOG.flush()
    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer.request_queue_size = 128
    ThreadingHTTPServer((a.host, a.port), H).serve_forever()
PYEOF
  cat > "$APP_DIR/load_lab.py" <<'PYEOF'
# -*- coding: utf-8 -*-
"""SE-TS-002 lab load generator (training only)
- Sends requests at the target RPS (requests per second) and logs each 10 s window to $LOGS_DIRECTORY/load.log.
  request mix: product lookup (id 1-50, a new rid each time) 2/3, create order 1/3, plus one sales report every N requests
  format: epoch=SECONDS window_s=WINDOW target_rps=TARGET offered=DUE (=sent+skipped)
        sent=SENT ok=2xx rejected=4xx exp400=0 (no intended rejections in this lab) error=5xx or connect failure timeout=TIMEOUTS
        skipped=NOT SENT because pending requests were over the cap (150) inflight=WAITING for a response when logged
        avg_s=average response time of finished requests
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
PYEOF
  cat > "$APP_DIR/export_batch.py" <<'PYEOF'
# -*- coding: utf-8 -*-
"""SE-TS-002 lab settlement export batch (training only)
- Each run processes EXPORT_MB of data.
  --mode full   : loads everything into memory at once (peak about EXPORT_MB)
  --mode stream : processes CHUNK_MB at a time and drops it right away (peak about CHUNK_MB)
- Each run logs its start and end to $LOGS_DIRECTORY/batch.log.
  format: epoch=SECONDS event=start|end mode=… export_mb=… chunk_mb=… peak_mb=… run_seconds=… status=ok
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
            parts = [b"\x01" * MB for _ in range(a.export_mb)]   # load everything into memory
            peak = len(parts)
            time.sleep(a.hold_s)                                  # hold it while sorting and converting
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
PYEOF
  cat > "$APP_DIR/mem_guard.py" <<'PYEOF'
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
PYEOF
  cat > "$APP_DIR/backup_job.sh" <<'SHEOF'
#!/usr/bin/env bash
# SE-TS-002 lab backup job (training only)
# Reads a backup file as large as RAM from start to end every 20 s (what it reads stays in the page cache).
# The file is a sparse file, so it uses no disk space.
set -u
F="${STATE_DIRECTORY:-/tmp}/archive.img"
LOG="${LOGS_DIRECTORY:-/tmp}/backup.log"
SIZE_KB=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
[[ -f $F ]] || truncate -s "${SIZE_KB}K" "$F"
while true; do
  s=$(date +%s.%N)
  dd if="$F" of=/dev/null bs=1M status=none; rc=$?
  e=$(date +%s.%N)
  st=ok; [[ $rc -eq 0 ]] || st=fail
  printf 'epoch=%s read_mb=%s run_seconds=%s status=%s\n' "$(date +%s)" "$((SIZE_KB / 1024))" \
    "$(awk -v a="$s" -v b="$e" 'BEGIN{printf "%.2f", b-a}')" "$st" >> "$LOG"
  sleep 20
done
SHEOF
  chmod 755 "$APP_DIR/backup_job.sh"
}

write_units() {
  cat > "$UNIT_DIR/$SLICE" <<EOF
# $LAB_TAG: slice that holds the lab app and the batch job. In the labs this 1 GiB plays the 'server memory'
# (a lab device so the whole VM never runs out of memory)
[Unit]
Description=$LAB_ID lab slice (training only)

[Slice]
MemoryAccounting=yes
MemoryMax=1G
MemorySwapMax=0
EOF
  cat > "$UNIT_DIR/se-ts-002-api.service" <<EOF
# $LAB_TAG
[Unit]
Description=$LAB_ID lab order API (training only)
StartLimitIntervalSec=0

[Service]
Slice=$SLICE
EnvironmentFile=$ETC_DIR/api.env
ExecStart=/usr/bin/python3 $APP_DIR/order_api_lab.py --host 127.0.0.1 --port $PORT --cache-key \${CACHE_KEY} --cache-max \${CACHE_MAX} --catalog \${CATALOG}
DynamicUser=yes
LogsDirectory=se-ts-002-api
MemoryAccounting=yes
MemorySwapMax=0
OOMPolicy=stop
Restart=always
RestartSec=2
EOF
  cat > "$UNIT_DIR/se-ts-002-load.service" <<EOF
# $LAB_TAG
[Unit]
Description=$LAB_ID lab load generator (training only)
After=se-ts-002-api.service

[Service]
EnvironmentFile=$ETC_DIR/load.env
ExecStart=/usr/bin/python3 $APP_DIR/load_lab.py --url $BASE_URL \$LOAD_ARGS
DynamicUser=yes
LogsDirectory=se-ts-002-load
Restart=on-failure
EOF
  cat > "$UNIT_DIR/se-ts-002-batch.service" <<EOF
# $LAB_TAG
[Unit]
Description=$LAB_ID lab settlement export batch (training only)
StartLimitIntervalSec=0

[Service]
Slice=$SLICE
EnvironmentFile=$ETC_DIR/batch.env
ExecStart=/usr/bin/python3 $APP_DIR/export_batch.py --mode \${EXPORT_MODE} --export-mb \${EXPORT_MB} --chunk-mb \${CHUNK_MB}
DynamicUser=yes
LogsDirectory=se-ts-002-batch
MemoryAccounting=yes
MemorySwapMax=0
OOMPolicy=stop
Restart=always
RestartSec=2
EOF
  cat > "$UNIT_DIR/se-ts-002-guard.service" <<EOF
# $LAB_TAG
[Unit]
Description=$LAB_ID lab memory guard (training only)

[Service]
EnvironmentFile=$ETC_DIR/guard.env
ExecStart=/usr/bin/python3 $APP_DIR/mem_guard.py --metric \${GUARD_METRIC} --limit \${GUARD_LIMIT_PCT} --unit se-ts-002-api.service
LogsDirectory=se-ts-002-guard
ProtectHome=yes
Restart=on-failure
EOF
  cat > "$UNIT_DIR/se-ts-002-backup.service" <<EOF
# $LAB_TAG
[Unit]
Description=$LAB_ID lab backup job (training only)

[Service]
ExecStart=$APP_DIR/backup_job.sh
DynamicUser=yes
StateDirectory=se-ts-002-backup
LogsDirectory=se-ts-002-backup
Restart=on-failure
EOF
  write_dropins
  systemctl daemon-reload
}

write_dropins() {
  mkdir -p "$API_DROPIN_DIR" "$BATCH_DROPIN_DIR"
  cat > "$API_DROPIN" <<EOF
# $LAB_TAG: order API memory limit (set from the usage measured at rollout)
[Service]
MemoryMax=$API_MAX_DEFAULT
EOF
  cat > "$BATCH_DROPIN" <<EOF
# $LAB_TAG: keeps the settlement batch out of OOM killer victim selection (set by the ops team)
[Service]
OOMScoreAdjust=-1000
EOF
}

# normal config. Each lab changes only part of it.
write_baseline_config() {
  mkdir -p "$ETC_DIR"; touch "$ETC_DIR/$MARK"
  cat > "$ETC_DIR/api.env" <<'EOF'
# order API settings (after a change: systemctl restart se-ts-002-api)
# CACHE_KEY: product (cache by product ID) | url (cache by the full request URL)
# CACHE_MAX: max cache entries (0 = no limit). One entry is about 100KB (500 entries = about 50MB)
# CATALOG  : product catalog version (loaded into memory at startup)
CACHE_KEY=product
CACHE_MAX=500
CATALOG=v1
EOF
  cat > "$ETC_DIR/load.env" <<EOF
# load settings (do not change during the labs)
LOAD_ARGS=$LOAD_ARGS_STD
EOF
  cat > "$ETC_DIR/batch.env" <<'EOF'
# settlement export batch settings (after a change: systemctl restart se-ts-002-batch)
# EXPORT_MODE: stream (process in chunks) | full (load everything into memory at once)
EXPORT_MODE=stream
EXPORT_MB=960
CHUNK_MB=64
EOF
  cat > "$ETC_DIR/guard.env" <<'EOF'
# memory guard settings (after a change: systemctl restart se-ts-002-guard)
# GUARD_METRIC: available (based on MemAvailable) | free (based on MemFree)
# restarts the order API when usage is over GUARD_LIMIT_PCT (%) twice in a row
GUARD_METRIC=available
GUARD_LIMIT_PCT=85
EOF
}

remove_lab_dropins() {
  # remove only lab drop-ins and the memory/CPU files set-property made on lab units.
  # systemctl revert is not used (it removes every drop-in of the unit).
  local d f u left
  for f in "$API_DROPIN" "$BATCH_DROPIN"; do
    [[ -L $(dirname "$f") ]] && continue
    lab_owned_file "$f" && rm -f "$f"
  done
  for d in "${CTRL_DIRS[@]}"; do
    for u in "${PROP_UNITS[@]}"; do
      [[ -L $d || -L $d/$u.d ]] && continue
      for f in "$d/$u.d"/50-*.conf; do
        [[ -e $f ]] || continue
        setprop_file "$f" && rm -f "$f"
      done
      rmdir "$d/$u.d" 2>/dev/null || true
    done
  done
  for d in "$API_DROPIN_DIR" "$BATCH_DROPIN_DIR"; do
    [[ -d $d && ! -L $d ]] && rmdir "$d" 2>/dev/null || true
  done
  for d in "$API_DROPIN_DIR" "$BATCH_DROPIN_DIR" "${CTRL_DIRS[@]/%//se-ts-002-api.service.d}" "${CTRL_DIRS[@]/%//se-ts-002-batch.service.d}" "${CTRL_DIRS[@]/%//$SLICE.d}"; do
    if [[ -d $d ]]; then
      left=$(find "$d" -mindepth 1 -maxdepth 1 2>/dev/null | tr '\n' ' ')
      [[ -n $left ]] && c_ylw "  [lab] left your own drop-ins in place: $left"
    fi
  done
  return 0
}

allowed_unit() { local f; while read -r f; do [[ $1 == "$UNIT_DIR/$f" ]] && return 0; done < <(all_unit_files); return 1; }
allowed_log()  { local n; for n in "${LOGNAMES[@]}"; do [[ $1 == "$n" ]] && return 0; done; return 1; }

# shellcheck disable=SC2120  # called with keep-state from the setup failure trap
cleanup_assets() {
  # remove only manifest entries that are lab paths and carry the lab tag.
  # with $1 == keep-state the install record (STATE_DIR) stays (kept after a failed setup)
  local keep="${1:-}" kind path u n
  [[ -f $STATE_DIR/manifest ]] || return 0
  for u in "${UNITS[@]}"; do systemctl stop "$u.service" >/dev/null 2>&1 || true; done
  systemctl stop "$SLICE" >/dev/null 2>&1 || true
  remove_lab_dropins
  while read -r kind path; do
    case $kind in
      unit)
        if ! allowed_unit "$path" || [[ -L $path ]]; then c_ylw "  [lab] skipped, does not match the record: $kind $path"; continue; fi
        [[ -e $path ]] || continue
        if ! grep -q "$LAB_TAG" "$path"; then c_ylw "  [lab] not removed, no lab tag: $path"; continue; fi
        u=$(basename "$path")
        systemctl disable "$u" >/dev/null 2>&1 || true
        rm -f "$path"
        systemctl reset-failed "$u" >/dev/null 2>&1 || true ;;
      logname)
        n=$path
        if ! allowed_log "$n"; then c_ylw "  [lab] skipped, does not match the record: $kind $n"; continue; fi
        rm -rf "${LOG_ROOT:?}/private/$n" "${LIB_ROOT:?}/private/$n"
        [[ -L $LOG_ROOT/$n ]] && rm -f "$LOG_ROOT/$n"
        [[ -L $LIB_ROOT/$n ]] && rm -f "$LIB_ROOT/$n"
        [[ -d $LOG_ROOT/$n && ! -L $LOG_ROOT/$n ]] && rm -rf "${LOG_ROOT:?}/$n"
        [[ -d $LIB_ROOT/$n && ! -L $LIB_ROOT/$n ]] && rm -rf "${LIB_ROOT:?}/$n" ;;
      dir)
        case $path in "$APP_DIR"|"$ETC_DIR"|"$STATE_DIR") ;; *) c_ylw "  [lab] skipped, does not match the record: $kind $path"; continue ;; esac
        [[ $path == "$STATE_DIR" ]] && continue          # the install record is handled last
        [[ -L $path ]] && { c_ylw "  [lab] not removed, it is a symlink: $path"; continue; }
        [[ -f $path/$MARK ]] && rm -rf "$path" ;;
      *) c_ylw "  [lab] unknown record: $kind $path" ;;
    esac
  done < <(tac "$STATE_DIR/manifest")
  systemctl daemon-reload
  if [[ $keep != keep-state && -f $STATE_DIR/$MARK && ! -L $STATE_DIR ]]; then rm -rf "$STATE_DIR"; fi
}

check_host() {
  # built for a 4 GB VM. Needs the cgroup v2 memory controller
  local mem n
  grep -qw memory "$CG_ROOT/cgroup.controllers" 2>/dev/null || die "The cgroup v2 memory controller is missing ($CG_ROOT/cgroup.controllers). Run this on a Rocky Linux 10 or Ubuntu 26.04 VM."
  mem=$(awk '/^MemTotal:/{print $2}' "$MEMINFO")
  if (( mem < MIN_MEM_KB )) && [[ ${SE_TS_ALLOW_SMALL:-} != 1 ]]; then
    die "This VM has $((mem / 1024)) MiB of memory. The labs are built for a 4 GB VM (lab 2 fills the 1 GiB slice). Give the VM 4 GB and run again. (To go ahead anyway: sudo SE_TS_ALLOW_SMALL=1 bash lab.sh setup)"
  fi
  n=$(nproc)
  (( n >= 4 )) || c_ylw "[lab] This VM has ${n} vCPUs. Acceptance tests used 4. If the response time checks fail, give the VM 4 vCPUs."
  if [[ -n $(swapon --noheadings 2>/dev/null || true) ]]; then
    c_ylw "[lab] Swap is on. Lab services are set to MemorySwapMax=0 so they do not use swap (keeps lab results consistent)."
  fi
}

setup() {
  local f n
  need_root setup
  detect_os
  if installed; then info "already installed."; return 0; fi
  check_host
  [[ $OS_TARGET == yes ]] || c_ylw "[lab] This OS version is not a target (${OS_PRETTY}). Going ahead."
  preflight
  mkdir -p "$STATE_DIR"; touch "$STATE_DIR/$MARK"
  [[ -f $STATE_DIR/manifest ]] || : > "$STATE_DIR/manifest"
  # shellcheck disable=SC2154
  trap 'rc=$?; if [[ $rc -ne 0 ]]; then c_red "[lab] setup failed (code $rc). Removing what was created; the record stays in $STATE_DIR."; cleanup_assets keep-state || true; echo "rc=$rc date=$(date -Is)" >> "$STATE_DIR/setup-failed"; c_ylw "[lab] to remove the record too: sudo bash $0 cleanup"; fi' EXIT
  manifest_once dir "$STATE_DIR"
  pkg_snapshot > "$STATE_DIR/pkgs.before"
  install_packages
  pkg_snapshot > "$STATE_DIR/pkgs.after"
  comm -13 "$STATE_DIR/pkgs.before" "$STATE_DIR/pkgs.after" >> "$STATE_DIR/pkgs.changed" || true
  manifest_once dir "$APP_DIR"; write_app
  manifest_once dir "$ETC_DIR"; write_baseline_config
  while read -r f; do manifest_once unit "$UNIT_DIR/$f"; done < <(all_unit_files)
  for n in "${LOGNAMES[@]}"; do manifest_once logname "$n"; done
  write_units
  trap - EXIT
  echo "lab=$LAB_ID version=$LAB_VERSION os=$OS_FAMILY date=$(date -Is)" > "$STATE_DIR/installed"
  rm -f "$STATE_DIR/setup-failed"
  c_grn "[lab] setup done ($LAB_ID lab $LAB_VERSION)."
  info "$(wc -l < "$STATE_DIR/pkgs.changed") packages were installed or changed by this setup (list: $STATE_DIR/pkgs.changed)"
  info "cleanup does not remove packages. To get the VM fully back, restore the snapshot."
}

# ---------------------------------------------------------------- scenarios
stop_all() {
  systemctl stop "${UNITS[@]/%/.service}" >/dev/null 2>&1 || true
  remove_lab_dropins   # remove only lab drop-ins and set-property files (no revert)
  systemctl daemon-reload
}

truncate_logs() {
  local f
  for f in "$API_LOG" "$LOAD_LOG" "$BATCH_LOG" "$GUARD_LOG" "$BACKUP_LOG"; do [[ -f $f ]] && : > "$f"; done
  return 0
}

prepare_baseline() {
  assert_lab_owned
  stop_all
  write_baseline_config
  write_units
  truncate_logs
  for u in "${UNITS[@]}"; do systemctl reset-failed "$u.service" >/dev/null 2>&1 || true; done
}

reset() {
  need_root reset
  installed || die "Not installed."
  prepare_baseline
  rm -f "$STATE_DIR/current"
  c_grn "[lab] back to the normal state (all lab services stopped)."
}

start() {
  local n="${1:-}" MSG
  [[ $n =~ ^[1-4]$ ]] || die "Give a lab number (1 to 4): sudo bash $0 start 1"
  need_root start
  installed || setup
  prepare_baseline
  case $n in
    1)
      sed -i 's/^CACHE_KEY=.*/CACHE_KEY=url/; s/^CACHE_MAX=.*/CACHE_MAX=0/' "$ETC_DIR/api.env"
      systemctl start se-ts-002-api se-ts-002-load
      MSG="Report: the order API restarts every few minutes, and requests fail each time."
      ;;
    2)
      sed -i 's/^EXPORT_MODE=.*/EXPORT_MODE=full/' "$ETC_DIR/batch.env"
      systemctl start se-ts-002-api se-ts-002-load se-ts-002-batch
      MSG="Report: the order API restarts over and over at short intervals, and requests fail each time."
      ;;
    3)
      sed -i 's/^GUARD_METRIC=.*/GUARD_METRIC=free/' "$ETC_DIR/guard.env"
      systemctl start se-ts-002-api se-ts-002-load se-ts-002-backup se-ts-002-guard
      MSG="Report: the order API restarts about once a minute, and requests fail each time."
      ;;
    4)
      sed -i 's/^CATALOG=.*/CATALOG=v2/' "$ETC_DIR/api.env"
      systemctl start se-ts-002-api se-ts-002-load
      MSG="Report: the order API restarts again within tens of seconds, and requests often fail."
      ;;
  esac
  echo "$n" > "$STATE_DIR/current"
  echo
  c_ylw "== Lab $n started =="
  echo "$MSG"
  echo "App: $BASE_URL"
  echo "Logs: $API_LOG  /  load results: $LOAD_LOG"
  echo "Collect evidence, find the cause, fix it, then run:  sudo bash $0 check $n"
  echo "(wait 2 to 3 minutes for the symptoms to build up)"
}

# ---------------------------------------------------------------- self-check
pass=0; fail=0
ok()   { c_grn "  [PASS] $*"; pass=$((pass+1)); }
ng()   { c_red "  [FAIL] $*"; fail=$((fail+1)); }
note() { c_ylw "  [NOTE] $*"; }
lt()   { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a<b)}'; }

probe() {
  local method="$1" path="$2" expect="$3" limit="$4" n="${5:-10}" good=0 worst=0 out code t i
  for i in $(seq "$n"); do
    (( good + n - i + 1 >= n - 1 )) || break
    if [[ $method == POST ]]; then
      out=$(curl -s -o /dev/null --max-time 5 -w '%{http_code} %{time_total}' -H 'Content-Type: application/json' -d '{"item":1}' "$BASE_URL$path" || true)
    else
      out=$(curl -s -o /dev/null --max-time 5 -w '%{http_code} %{time_total}' "$BASE_URL$path" || true)
    fi
    code=${out%% *}; t=${out##* }; [[ $t =~ ^[0-9.]+$ ]] || t=5
    [[ $code == "$expect" ]] && lt "$t" "$limit" && good=$((good+1))
    [[ $code == "$expect" ]] || t=5
    lt "$worst" "$t" && worst=$t
    sleep 0.2
  done
  echo "$good $worst"
}

check_probe() {
  local label="$1" n="${6:-10}" r good worst
  r=$(probe "$2" "$3" "$4" "$5" "$n"); good=${r% *}; worst=${r#* }
  if [[ $good -ge $((n - 1)) ]]; then ok "$label: ${good} of ${n} returned $4 in under ${5}s (slowest ${worst}s)"
  else ng "$label: below target (at least $((n - 1)) of ${n} return $4 in under ${5}s): ${good} good, slowest ${worst}s (5s = timeout)"; fi
}

main_pid() { systemctl show -p MainPID --value "$1" 2>/dev/null || echo 0; }
n_restarts() { systemctl show -p NRestarts --value "$1" 2>/dev/null || echo 0; }
running_cmdline() { local p; p=$(main_pid "$1"); [[ ${p:-0} -gt 0 ]] && tr '\0' ' ' < "/proc/$p/cmdline"; }
cg_of() {   # empty while the service is stopped or restarting (so the root cgroup is never read by mistake)
  local g; g=$(systemctl show -p ControlGroup --value "$1" 2>/dev/null)
  [[ -n $g ]] && echo "$CG_ROOT$g"; return 0; }
cg_val() { cat "$1/$2" 2>/dev/null || true; }
cg_stat() { awk -v k="$2" '$1==k{print $2}' "$1/memory.stat" 2>/dev/null || true; }
cg_event() { awk -v k="$2" '$1==k{print $2}' "$1/memory.events" 2>/dev/null || echo 0; }
mib() { awk -v b="$1" 'BEGIN{ if (b=="max" || b=="") print b; else printf "%.0fMiB", b/1048576 }'; }

# judge one load log line (same rules that passed independent QA in the previous lecture lab). Args: line expected_reject_ratio [target rps]
judge_load_line() {
  awk -v line="$1" -v rexp="$2" -v want="${3:-}" 'BEGIN{
    n=split(line, f, " "); for(i=1;i<=n;i++){ split(f[i], kv, "="); v[kv[1]]=kv[2] }
    m=split("target_rps window_s offered sent ok rejected exp400 error timeout skipped inflight", req, " ")
    for (i=1;i<=m;i++) if (!(req[i] in v)) miss=1
    tr=v["target_rps"]+0; w=v["window_s"]+0; off=v["offered"]+0; se=v["sent"]+0; ok=v["ok"]+0
    rj=v["rejected"]+0; e4=v["exp400"]+0; er=v["error"]+0; to=v["timeout"]+0; sk=v["skipped"]+0; inf=v["inflight"]+0
    done=ok+rj+er+to
    msg=sprintf("target %g/s x %.0fs = %.0f, due %d, sent %d, done %d (ok %d, rejected %d, error %d, timeout %d), not sent %d, in flight %d", tr, w, tr*w, off, se, done, ok, rj, er, to, sk, inf)
    why=""
    if (miss || tr<=0) why=why " wrong log format"
    else {
      if (want != "" && tr != want+0) why=why " logged target rate differs from the lab value (" want "/s)"
      if (w < 9 || w > 11) why=why " window is not 10 s"
      if (off < tr*w*0.9) why=why " below the target rate"
      if (se < off*0.98) why=why " many requests not sent (backlog)"
      if (done < se*0.9) why=why " most sent requests did not finish"
      if (er+to > done*0.02) why=why " too many errors or timeouts"
      if (ok < done*(1-rexp-0.05)) why=why " too few good responses"
      if (rj > done*(rexp+0.05)) why=why " too many rejections"
      if (rexp > 0 && e4 < done*(rexp-0.05)) why=why " too few of the intended rejections (400)"
      if (rj-e4 > done*0.02) why=why " too many unexpected 4xx"
      if (inf > tr) why=why " responses are piling up"
    }
    if (why=="") print "OK " msg; else print "NG " msg " →" why
  }'
}

check_load_health() {
  # PASS needs 2 consecutive new 10 s windows that meet the target (waits up to LOAD_SETTLE_S s)
  local want got t0 lines r i a b ra rb deadline cmd wrps
  want="$LOAD_ARGS_STD"
  got=$(sed -n 's/^LOAD_ARGS=//p' "$ETC_DIR/load.env" 2>/dev/null | tail -1)
  if [[ $got != "$want" ]]; then ng "The load settings were changed (expected: $want / now: ${got:-none}). Sending fewer requests is not a fix"; return; fi
  cmd=$(running_cmdline se-ts-002-load || true); cmd=" ${cmd% } "
  if [[ $cmd != *" $want "* ]]; then ng "The running load generator has different arguments (expected: $want / running: ${cmd:- none }). If you changed the settings, undo it and restart se-ts-002-load"; return; fi
  [[ $want =~ --rps\ ([0-9.]+) ]] && wrps=${BASH_REMATCH[1]}
  t0=$(date +%s); deadline=$((t0 + ${LOAD_SETTLE_S:-120}))
  a=""; b=""; ra=""; rb=""
  for ((i = 0; i < ${LOAD_SETTLE_S:-120} + 25; i++)); do
    lines=$(awk -v t="$t0" -F'[= ]' '$1=="epoch" && $2>t' "$LOAD_LOG" 2>/dev/null | tail -2 || true)
    if [[ $(grep -c . <<< "$lines") -ge 2 ]]; then
      a=$(sed -n 1p <<< "$lines"); b=$(sed -n 2p <<< "$lines")
      ra=$(judge_load_line "$a" 0 "$wrps"); rb=$(judge_load_line "$b" 0 "$wrps")
      [[ $ra == OK* && $rb == OK* ]] && break
      (( $(date +%s) >= deadline )) && break
    fi
    sleep 1
  done
  if [[ -z $b ]]; then ng "No new records from the load generator (the load may have stopped, $LOAD_LOG)"; return; fi
  i=0
  for r in "$ra" "$rb"; do
    i=$((i+1))
    if [[ $r == OK* ]]; then ok "load window $i OK: ${r#OK }"; else ng "load window $i not OK: ${r#NG }"; fi
  done
}

# values at the start of the check (baseline for restarts and OOM kills)
mark_start() {
  T0=$(date +%s)
  PID0=$(main_pid se-ts-002-api); NR0=$(n_restarts se-ts-002-api)
  SLICE_CG="$CG_ROOT/$SLICE"; OOM0=$(cg_event "$SLICE_CG" oom_kill)
}

# any restart or OOM kill during the check? Returns 0 if so, reason in RESTART_WHY
restarted_since_start() {
  local p nr oom
  p=$(main_pid se-ts-002-api); nr=$(n_restarts se-ts-002-api); oom=$(cg_event "$SLICE_CG" oom_kill)
  RESTART_WHY=""
  [[ $p == "$PID0" && ${p:-0} -gt 0 ]] || RESTART_WHY+=" order API process changed (PID $PID0->${p:-none})"
  [[ $nr == "$NR0" ]] || RESTART_WHY+=" $((nr - NR0)) automatic restarts"
  [[ ${oom:-0} == "${OOM0:-0}" ]] || RESTART_WHY+=" $((oom - OOM0)) OOM kills in the slice"
  [[ -n $RESTART_WHY ]]
}

report_no_restart() {
  local secs=$(( $(date +%s) - T0 ))
  if restarted_since_start; then ng "restart or OOM kill during the ${secs}s check:${RESTART_WHY}"
  else ok "no order API restart or OOM kill during the ${secs}s check (PID $PID0 kept)"; fi
}

observe_until() {   # observe_until SECONDS : stops right away on a restart
  local end=$(( T0 + $1 ))
  while (( $(date +%s) < end )); do restarted_since_start && return 1; sleep 2; done
  return 0
}

check_api_limit() {   # removing the limit removes a safety net
  local cg mx
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do   # wait a moment if it is restarting
    cg=$(cg_of se-ts-002-api); mx=""; [[ -n $cg ]] && mx=$(cg_val "$cg" memory.max)
    [[ -n $mx ]] && break; sleep "${CG_WAIT_S:-1}"
  done
  if [[ -z $mx ]]; then ng "The order API is not running (it may be restarting), so its memory limit (memory.max) could not be read"; return; fi
  if [[ $mx == max ]]; then ng "The order API has no memory limit (memory.max=max). Without a limit, other services are at risk too"; return; fi
  ok "order API memory limit kept: memory.max=$(mib "$mx")"
  [[ $mx == "$(to_bytes "$API_MAX_DEFAULT")" ]] || note "the limit differs from the lab start value ($API_MAX_DEFAULT): $(mib "$mx")"
}

check_slice_limit() {
  local mx
  mx=$(cg_val "$CG_ROOT/$SLICE" memory.max)
  if [[ $mx == "$SLICE_MAX_BYTES" ]]; then ok "slice ('server memory') limit still 1GiB"
  else ng "The slice limit was changed (memory.max=${mx:-unreadable}). In this lab the slice is the server memory. Raising it adds hardware; it does not fix the cause"; fi
}

check1() {
  local cmd cg s="" v r deadline
  cmd=$(running_cmdline se-ts-002-api || true)
  check_api_limit
  cg=$(cg_of se-ts-002-api)
  deadline=$(( T0 + ${GROWTH_MAX_S:-180} ))
  r="WAIT"
  while :; do
    v=$(cg_stat "$cg" anon); [[ -n $v ]] && s="$s $v"
    if restarted_since_start; then r="NG restarted during the check:${RESTART_WHY}"; break; fi
    r=$(judge_growth "${s# }" 6)
    [[ $r == OK* ]] && break
    (( $(date +%s) >= deadline )) && break
    sleep 10
    cg=$(cg_of se-ts-002-api)
  done
  case $r in
    OK*) ok "order API memory (anon) stopped growing: ${r#OK }" ;;
    WAIT*) ng "Not enough samples to judge the memory trend: ${r#WAIT } (cgroup $cg)" ;;
    *) ng "Order API memory keeps growing: ${r#NG }. Raising the limit only makes the restarts less frequent" ;;
  esac
  note "running settings: ${cmd:-unknown} / memory.peak $(mib "$(cg_val "$cg" memory.peak)")"
  report_no_restart
}

check2() {
  local cmd line r t_end
  check_slice_limit
  systemctl is-active --quiet se-ts-002-batch && ok "settlement batch running" || ng "The settlement batch is stopped (turning the batch off is not a fix)"
  cmd=$(running_cmdline se-ts-002-batch || true)
  [[ " $cmd " == *" --export-mb 960 "* ]] || ng "The running batch has a different export size than the lab value (--export-mb 960): ${cmd:-unknown}"
  # wait for one batch run that ends after the check started (up to 90 s), and watch at least 60 s for restarts
  line=""; t_end=$(( T0 + 90 ))
  while (( $(date +%s) < t_end )); do
    line=$(awk -v t="$T0" -F'[= ]' '$1=="epoch" && $2>t && /event=end/' "$BATCH_LOG" 2>/dev/null | tail -1 || true)
    [[ -n $line ]] && break
    restarted_since_start && break
    sleep 2
  done
  if [[ -z $line ]]; then ng "No settlement batch run finished within 90 s (the batch may have been OOM-killed or stuck: $BATCH_LOG)"
  else
    r=$(judge_batch_line "$line" 960 256)
    if [[ $r == OK* ]]; then ok "one settlement batch run finished: ${r#OK }"; else ng "settlement batch: ${r#NG }"; fi
  fi
  restarted_since_start || observe_until 60 || true
  local bnr
  bnr=$(n_restarts se-ts-002-batch)
  [[ ${bnr:-0} == "${BNR0:-0}" ]] && ok "settlement batch not restarted" || ng "The settlement batch restarted $((bnr - BNR0)) times during the check (it may have been OOM-killed)"
  report_no_restart
}

check3() {
  local cmd gr t_end restarts maxp mt mf hi=0 p
  if systemctl is-active --quiet se-ts-002-guard; then ok "memory guard running"
  else ng "The memory guard is stopped (turning the guard off is not a fix)"; fi
  systemctl is-active --quiet se-ts-002-backup && ok "backup job running" || ng "The backup job is stopped (turning the job off is not a fix)"
  cmd=$(running_cmdline se-ts-002-guard || true); cmd=" ${cmd% } "
  if [[ $cmd == *" --metric available "* ]]; then ok "the running guard uses MemAvailable (available)"
  elif [[ $cmd == *" --metric free "* ]]; then ng "The running guard still uses MemFree (free) (did you change the setting without restarting it?)"
  else ng "Could not read the running guard arguments: ${cmd}"; fi
  if [[ $cmd == *" --limit 85 "* ]]; then ok "restart threshold still 85%"
  else ng "The restart threshold was changed (lab value 85%). Raising the threshold to hide the symptom is not a fix: ${cmd}"; fi
  # for 90 s: no guard restart, and the backup refilled the cache meanwhile (MemFree-based usage of 85% or more)
  t_end=$(( T0 + 90 ))
  while (( $(date +%s) < t_end )); do
    mt=$(awk '/^MemTotal:/{print $2}' "$MEMINFO"); mf=$(awk '/^MemFree:/{print $2}' "$MEMINFO")
    p=$(( (mt - mf) * 100 / mt )); (( p > hi )) && hi=$p
    restarted_since_start && break
    sleep 3
  done
  gr=$(guard_summary "$GUARD_LOG" "$T0"); restarts=${gr% *}; maxp=${gr#* }
  if (( hi >= 85 )); then ok "the page cache filled up again during the check (MemFree-based usage up to ${hi}%), so the check ran under the same conditions"
  else ng "MemFree-based usage only reached ${hi}% during the check, so the full-cache condition did not come back (check the backup job and any cache drops). Run check again under the same conditions"; fi
  if [[ $restarts -eq 0 ]]; then ok "the guard restarted nothing (highest usage it computed: ${maxp}%)"
  else ng "The guard restarted the order API ${restarts} times (highest usage it computed: ${maxp}%)"; fi
  report_no_restart
}

check4() {
  local cmd cg reps
  cmd=$(running_cmdline se-ts-002-api || true)
  if [[ " $cmd " == *" --catalog v2 "* ]]; then ok "the running API uses catalog v2"
  else ng "The catalog is not v2. Rolling back a feature the business needs is a temporary workaround, not a fix: ${cmd:-unknown}"; fi
  check_api_limit
  # for at least 75 s and while 3 or more sales report requests are served, no restart is allowed
  observe_until 75 || true
  cg=$(cg_of se-ts-002-api)
  # the access log has only the time of day, so requests since the check started are counted as lines after the start record
  reps=$(awk -v p="$PID0" '/^# start/{on=($3=="pid=" p)} on && $3=="/api/v1/report" && $4==200{c++} END{print c+0}' "$API_LOG" 2>/dev/null || echo 0)
  if (( reps >= 3 )); then ok "${reps} sales report requests served (by the current process)"
  else ng "The current process served only ${reps} sales report requests (3 or more needed)"; fi
  note "memory.peak $(mib "$(cg_val "$cg" memory.peak)") / memory.max $(mib "$(cg_val "$cg" memory.max)")"
  report_no_restart
}

check() {
  local n="${1:-}" cur
  [[ $n =~ ^[1-4]$ ]] || die "Give a lab number (1 to 4): sudo bash $0 check 1"
  need_root check
  installed || die "Not installed. First run: sudo bash $0 start $n"
  cur=$(cat "$STATE_DIR/current" 2>/dev/null || true)
  [[ $cur == "$n" ]] || die "The lab in progress is '${cur:-none}'. To check lab $n, first run: sudo bash $0 start $n"
  pass=0; fail=0
  echo "== Lab $n self-check (about 2 to 4 min) =="
  if systemctl is-active --quiet se-ts-002-api; then ok "order API service running"
  else ng "The order API service is stopped (stopping the service is not a fix)"; fi
  if systemctl is-active --quiet se-ts-002-load; then ok "load generator running"
  else ng "The load generator is stopped (cutting off requests is not a fix)"; fi
  mark_start; BNR0=$(n_restarts se-ts-002-batch)
  "check$n"
  # if something already failed, do not wait long for the load to settle (the result stays FAIL)
  [[ $fail -gt 0 ]] && LOAD_SETTLE_S=${LOAD_SETTLE_S_ONFAIL:-25}
  check_load_health
  check_probe "product lookup" GET /api/v1/products 200 0.5
  check_probe "create order" POST /api/v1/orders 201 0.5
  check_probe "sales report" GET /api/v1/report 200 2.0 3
  # still no restart after the load and response checks
  restarted_since_start && ng "restart or OOM kill in the last step of the check:${RESTART_WHY}"
  echo "lab $n $(date -Is) pass=$pass fail=$fail" >> "$STATE_DIR/results"
  echo
  if [[ $fail -eq 0 ]]; then
    success_banner "$n"
    echo "  ($pass checks passed) Compare your cause write-up with the answer key too. Before the next lab: sudo bash $0 reset"
    local done_all=1 k
    for k in 1 2 3 4; do grep -q "^lab $k .* fail=0$" "$STATE_DIR/results" || done_all=0; done
    [[ $done_all -eq 1 ]] && c_grn "  All 4 labs solved. Clean up: sudo bash $0 cleanup, then restore the VM snapshot"
    return 0
  fi
  c_red "Result: not solved yet ($fail checks failed)."
  echo "  Note: if you just changed a setting, make sure you restarted the service, then run check again in 1 to 2 minutes."
  return 1
}

success_banner() {
  local n="$1"
  c_grn "  ____                                 _ _ "
  c_grn " / ___| _   _  ___ ___ ___  ___ ___  | | |"
  c_grn " \\___ \\| | | |/ __/ __/ _ \\/ __/ __| | | |"
  c_grn "  ___) | |_| | (_| (_|  __/\\__ \\__ \\ |_|_|"
  c_grn " |____/ \\__,_|\\___\\___\\___||___/___/ (_|_)"
  echo
  c_grn "  Success!!  Lab $n solved. Your fix is right."
}

status() {
  local u
  detect_os
  echo "$LAB_ID lab v$LAB_VERSION"
  echo "OS: $OS_PRETTY (family=$OS_FAMILY, target version=$OS_TARGET; acceptance status: see Evidence)"
  if installed; then echo "Installed: $(cat "$STATE_DIR/installed")"; else echo "Installed: no"; fi
  echo "Lab in progress: $(cat "$STATE_DIR/current" 2>/dev/null || echo none)"
  for u in "${UNITS[@]}"; do printf '  %-18s %s\n' "$u" "$(systemctl is-active "$u" 2>/dev/null || true)"; done
}

cleanup() {
  need_root cleanup
  detect_os
  local yes="${1:-}"
  if ! installed; then
    if [[ -f $STATE_DIR/manifest && -f $STATE_DIR/$MARK ]]; then
      c_ylw "[lab] Found an unfinished setup. Removing only the recorded assets."
    else
      die "No install record from this lab. Nothing to remove."
    fi
  fi
  echo "Only these assets created by this lab will be removed (install record: $STATE_DIR/manifest):"
  sed 's/^/  - /' "$STATE_DIR/manifest"
  echo "Not removed: installed or upgraded packages (list kept as $PKG_REC_DIR/se-ts-lab-002-pkgs.changed.<time>.txt) and drop-ins you created"
  echo "To get the VM fully back to its earlier state, restore the VM snapshot after the cleanup."
  if [[ $yes != "-y" ]]; then
    read -r -p "Continue? [y/N] " ans
    [[ $ans == y || $ans == Y ]] || { echo "Cancelled."; exit 0; }
  fi
  local rec
  if [[ -s $STATE_DIR/pkgs.changed ]]; then
    rec="$PKG_REC_DIR/se-ts-lab-002-pkgs.changed.$(date +%Y%m%d-%H%M%S).txt"
    [[ -e $rec ]] && rec="${rec%.txt}.$$.txt"
    cp "$STATE_DIR/pkgs.changed" "$rec" && info "Package change list saved as $rec."
  fi
  cleanup_assets
  c_grn "[lab] Lab assets removed. Packages were left in place."
}

usage() {
  sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  cmd="${1:-}"; shift || true
  case "$cmd" in
    setup)   setup ;;
    start)   start "${1:-}" ;;
    check)   check "${1:-}" ;;
    reset)   reset ;;
    cleanup|restore|uninstall) cleanup "${1:-}" ;;
    status)  status ;;
    version) echo "$LAB_ID lab v$LAB_VERSION" ;;
    *)       usage; exit 2 ;;
  esac
fi
