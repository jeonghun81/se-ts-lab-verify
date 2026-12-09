#!/usr/bin/env bash
# =============================================================================
# SE-TS-001 lab "High CPU and Slow Responses"
#
#   sudo bash lab.sh setup        # install packages and the lab app (after a conflict check)
#   sudo bash lab.sh start 1      # start the lab 1 incident (runs setup first if needed)
#   sudo bash lab.sh check 1      # self-check: is the fix right? (exit 0 solved, 1 not yet, 2 usage error)
#   sudo bash lab.sh reset        # stop lab services, restore the normal config (keeps the install)
#   sudo bash lab.sh status       # current state
#   sudo bash lab.sh cleanup      # remove only the files and services this lab created (= restore.sh)
#
# OS     : Rocky Linux 10 (RHEL family, reference) / Ubuntu 26.04 LTS (Debian family)
# Caution: run on a dedicated lab VM only. Take a VM snapshot before you start.
#          Restoring the snapshot is the only way to get the VM fully back to its earlier state.
#          cleanup removes only lab assets; installed or upgraded packages stay.
#          The app listens on 127.0.0.1:8080 only and firewall settings are not changed.
# Version: en-0.1 (2026-12-09). Reference: Rocky Linux 10.3, 4 vCPU. Acceptance results: see Evidence
#          Ubuntu 26.04 support is still being verified
# =============================================================================
set -euo pipefail

LAB_VERSION="en-0.1"
APP_DIR=/opt/se-ts-lab
ETC_DIR=/etc/se-ts-lab
STATE_DIR=/var/lib/se-ts-lab
UNIT_DIR=/etc/systemd/system
UNITS=(se-ts-order-api se-ts-load se-ts-batch)
# Log directory per systemd DynamicUser service (one per service)
LOGNAMES=(se-ts-lab-api se-ts-lab-load se-ts-lab-batch)
API_LOG=/var/log/se-ts-lab-api/access.log
LOAD_LOG=/var/log/se-ts-lab-load/load.log
BATCH_LOG=/var/log/se-ts-lab-batch/batch.log
MARK=".se-ts-lab-owned"
LOG_ROOT=/var/log
LIB_ROOT=/var/lib
PKG_REC_DIR=/root
PORT=8080
BASE_URL="http://127.0.0.1:${PORT}"
DROPIN_DIR="$UNIT_DIR/se-ts-order-api.service.d"
DROPIN_FILE="$DROPIN_DIR/40-limits.conf"
LAB_TAG="SE-TS-001 lab"
# Drop-ins created by systemctl set-property (runtime / persistent)
CTRL_DIRS=(/run/systemd/system.control /etc/systemd/system.control)
# Where unit files can live (the same name in any of these is a conflict)
UNIT_PATHS=(/etc/systemd/system /run/systemd/system /etc/systemd/system.control /run/systemd/system.control /run/systemd/transient /usr/lib/systemd/system /lib/systemd/system /usr/local/lib/systemd/system)

c_red() { printf '\033[31m%s\033[0m\n' "$*"; }
c_grn() { printf '\033[32m%s\033[0m\n' "$*"; }
c_ylw() { printf '\033[33m%s\033[0m\n' "$*"; }
info()  { printf '[lab] %s\n' "$*"; }
die()   { c_red "[lab] $*"; exit 2; }

need_root() { [[ $EUID -eq 0 ]] || die "root is required: sudo bash $0 $*"; }
installed() { [[ -f $STATE_DIR/installed && -f $STATE_DIR/$MARK ]]; }

# ---------------------------------------------------------------- OS detection
detect_os() {
  [[ -r /etc/os-release ]] || die "/etc/os-release not found. Unsupported OS."
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_PRETTY="${PRETTY_NAME:-$ID}"
  case " ${ID:-} ${ID_LIKE:-} " in
    *" rhel "*|*" rocky "*|*" fedora "*|*" centos "*|*" almalinux "*) OS_FAMILY=rhel ;;
    *" debian "*|*" ubuntu "*) OS_FAMILY=debian ;;
    *) die "Unsupported OS: ${OS_PRETTY}" ;;
  esac
  case "${ID}:${VERSION_ID:-}" in
    rocky:10*|ubuntu:26.04*) OS_TARGET=yes ;;   # only means a target version, not that acceptance tests passed
    *) OS_TARGET=no ;;
  esac
  command -v systemctl >/dev/null || die "systemd is required."
}

pkg_snapshot() {
  if [[ $OS_FAMILY == rhel ]]; then rpm -qa --qf '%{NAME} %{VERSION}-%{RELEASE}.%{ARCH}\n' | sort -u
  else dpkg-query -W -f='${db:Status-Abbrev} ${Package} ${Version}\n' | awk '$1=="ii"{print $2, $3}' | sort -u; fi
}

# ---------------------------------------------------------------- asset list (manifest)
# Record only what the lab creates; cleanup removes only what is in this list.
manifest_add() { mkdir -p "$STATE_DIR"; echo "$1 $2" >> "$STATE_DIR/manifest"; }

port_in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; }

exists() { [[ -e $1 || -L $1 ]]; }   # a broken symlink also counts as "exists"

# Lab-created drop-in: a regular file (not a symlink) with the lab tag
lab_owned_dropin() { [[ -f $1 && ! -L $1 ]] && grep -q "$LAB_TAG" "$1" 2>/dev/null; }
# CPUQuota file that systemctl set-property created for the lab service: regular file, set-property header, nothing but CPUQuota
setprop_cpuquota_file() {
  [[ -f $1 && ! -L $1 ]] || return 1
  grep -q 'set-property' "$1" 2>/dev/null || return 1
  ! grep -vE '^[[:space:]]*(#.*)?$|^\[Service\]$|^CPUQuota=' "$1" | grep -q .
}
# Before start/reset: the lab paths must still belong to the lab. Otherwise stop without changing anything
assert_lab_owned() {
  local p u bad=0
  for p in "$APP_DIR" "$ETC_DIR" "$STATE_DIR"; do
    if [[ -L $p ]] || { exists "$p" && [[ ! -f $p/$MARK ]]; }; then c_red "  Path not owned by the lab: $p"; bad=1; fi
  done
  for u in "${UNITS[@]}"; do
    if exists "$UNIT_DIR/$u.service" && ! lab_owned_dropin "$UNIT_DIR/$u.service"; then c_red "  Service file not owned by the lab: $UNIT_DIR/$u.service"; bad=1; fi
  done
  if [[ -L $DROPIN_DIR ]] || { exists "$DROPIN_DIR" && [[ ! -d $DROPIN_DIR ]]; }; then c_red "  Drop-in directory is not a regular directory: $DROPIN_DIR"; bad=1; fi
  if exists "$DROPIN_FILE" && ! lab_owned_dropin "$DROPIN_FILE"; then c_red "  Drop-in without the lab tag, or a link: $DROPIN_FILE"; bad=1; fi
  [[ $bad -eq 0 ]] || die "Files the lab did not create are in lab paths, so nothing was changed. Check the files above."
}

preflight() {
  # Never overwrite or delete existing things. Stop if any asset with the same name was not created by this lab
  local p u n d bad=0
  for p in "$APP_DIR" "$ETC_DIR" "$STATE_DIR"; do
    if [[ -L $p ]]; then c_red "  Path is a symlink: $p"; bad=1
    elif exists "$p" && [[ ! -f $p/$MARK ]]; then c_red "  Path already exists: $p (not created by this lab)"; bad=1; fi
  done
  for u in "${UNITS[@]}"; do
    for d in "${UNIT_PATHS[@]}"; do
      if exists "$d/$u.service"; then
        if [[ $d == "$UNIT_DIR" && ! -L $d/$u.service ]] && grep -q "$LAB_TAG" "$d/$u.service" 2>/dev/null; then :
        else c_red "  Service file already exists: $d/$u.service"; bad=1; fi
      fi
      if exists "$d/$u.service.d"; then
        # Conflict unless it is an empty drop-in directory left by the lab, or holds only the lab drop-in
        if [[ $d == "$UNIT_DIR" && $u == se-ts-order-api && -d $d/$u.service.d && ! -L $d/$u.service.d ]] \
           && [[ -z $(find "$d/$u.service.d" -mindepth 1 ! -path "$DROPIN_FILE" 2>/dev/null) ]] \
           && { ! exists "$DROPIN_FILE" || lab_owned_dropin "$DROPIN_FILE"; }; then :
        else c_red "  Drop-in config already exists: $d/$u.service.d"; bad=1; fi
      fi
    done
    if systemctl cat "$u.service" >/dev/null 2>&1 && ! exists "$UNIT_DIR/$u.service"; then
      c_red "  A service with the same name exists elsewhere: $u.service"; bad=1
    fi
  done
  for n in "${LOGNAMES[@]}"; do
    for p in "$LOG_ROOT/$n" "$LIB_ROOT/$n" "$LOG_ROOT/private/$n" "$LIB_ROOT/private/$n"; do
      if exists "$p" && ! grep -qx "logname $n" "$STATE_DIR/manifest" 2>/dev/null; then
        c_red "  Log or state path already exists: $p"; bad=1
      fi
    done
  done
  if port_in_use && ! systemctl is-active --quiet se-ts-order-api 2>/dev/null; then
    c_red "  Another program is using 127.0.0.1:$PORT"; bad=1
  fi
  [[ $bad -eq 0 ]] || die "Conflicts found, so nothing was installed or changed. Run this on a dedicated lab VM."
}

# ---------------------------------------------------------------- install
install_packages() {
  info "Installing packages (${OS_PRETTY})"
  if [[ $OS_FAMILY == rhel ]]; then
    dnf -y install sysstat curl python3 procps-ng strace >/dev/null
    dnf -y install perf >/dev/null || c_ylw "[lab] perf install failed. You can skip the perf steps."
  else
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq sysstat curl python3 procps strace >/dev/null
    apt-get install -y -qq linux-perf >/dev/null 2>&1 \
      || apt-get install -y -qq "linux-tools-$(uname -r)" linux-tools-common >/dev/null 2>&1 \
      || c_ylw "[lab] perf install failed. You can skip the perf steps."
  fi
}

write_app() {
  mkdir -p "$APP_DIR"; touch "$APP_DIR/$MARK"
  cat > "$APP_DIR/order_api_lab.py" <<'PYEOF'
# -*- coding: utf-8 -*-
"""SE-TS-001 lab order API (for training only, never for production)
- N worker processes share one port with SO_REUSEPORT (synchronous workers, one request at a time).
- POST /api/v1/orders  : checks delivery_memo with a regex (201 accepted, 400 not allowed)
- GET  /api/v1/report  : normal report request that uses tens of ms of CPU
- GET  /api/v1/products: light lookup
- Access log: $LOGS_DIRECTORY/access.log
  Format: time method path channel status seconds-inside-worker
"""
import argparse, json, os, re, socket, sys, time
from http.server import BaseHTTPRequestHandler, HTTPServer

PATTERNS = {
    "v2.14.0": re.compile(r'^([0-9A-Za-z]+\s?)*$'),
    "fixed":   re.compile(r'^[0-9A-Za-z]+(?:\s[0-9A-Za-z]+)*\s?$'),
    "none":    None,
}
PATTERN = None
LOG = sys.stdout


class H(BaseHTTPRequestHandler):
    timeout = 10   # so a connection that sends nothing does not tie up a worker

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
        ch = self.headers.get("X-Channel", "-")
        LOG.write(f"{time.strftime('%H:%M:%S')} {self.command} {self.path} {ch} {code} {time.perf_counter() - t0:.4f}\n")
        LOG.flush()

    def do_GET(self):
        t0 = time.perf_counter()
        if self.path.startswith("/api/v1/report"):
            sum(i * i for i in range(600000))
        else:
            sum(i * i for i in range(20000))
        self._send(200, {"ok": True})
        self._log(200, t0)

    def do_POST(self):
        t0 = time.perf_counter()
        n = int(self.headers.get("Content-Length", 0))
        try:
            data = json.loads(self.rfile.read(n) or b"{}")
        except ValueError:
            data = {}
        memo = data.get("delivery_memo", "")
        if memo and PATTERN is not None and not PATTERN.match(memo):
            code, body = 400, {"error": "invalid delivery_memo"}
        else:
            code, body = 201, {"order": "created"}
        self._send(code, body)
        self._log(code, t0)


def serve(host, port):
    srv = HTTPServer((host, port), H, bind_and_activate=False)
    srv.socket.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
    srv.server_bind()
    srv.server_activate()
    srv.serve_forever()


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--workers", type=int, default=4)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8080)
    ap.add_argument("--pattern", choices=list(PATTERNS), default="fixed")
    a = ap.parse_args()
    PATTERN = PATTERNS[a.pattern]
    d = os.environ.get("LOGS_DIRECTORY")
    if d:
        LOG = open(os.path.join(d.split(":")[0], "access.log"), "a", encoding="utf-8")
    LOG.write(f"# start master={os.getpid()} workers={a.workers} pattern={a.pattern}\n"); LOG.flush()
    pids = []
    for _ in range(max(1, a.workers)):
        pid = os.fork()
        if pid == 0:
            serve(a.host, a.port)
            os._exit(0)
        pids.append(pid)
    LOG.write("# worker pids: " + " ".join(map(str, pids)) + "\n"); LOG.flush()
    for p in pids:
        os.waitpid(p, 0)
PYEOF

  cat > "$APP_DIR/load_lab.py" <<'PYEOF'
# -*- coding: utf-8 -*-
"""SE-TS-001 lab load generator (for training)
- Sends requests at the target RPS (requests per second) and writes each 10 s window to $LOGS_DIRECTORY/load.log.
  Format: epoch=seconds window_s=window length target_rps=target offered=should have sent (=sent+skipped)
        sent=actually sent ok=2xx rejected=4xx exp400=intended rejections among them (partner B format -> 400) error=5xx or connection failure timeout=timed out
        skipped=not sent because pending requests hit the cap (150) inflight=still waiting for a response at write time
        avg_s=average response time of completed requests
  ok, rejected etc. count requests that *finished* in the window, so requests sent in an earlier window can be included.
"""
import argparse, json, os, sys, threading, time, urllib.error, urllib.request

GOOD_MEMO = "Please leave it at the door"
BAD_MEMO = "LeaveAtReceptionIfNoAnswer#B1029"
MODE = "orders"
LOCK = threading.Lock()
ST = dict(sent=0, ok=0, rejected=0, exp400=0, error=0, timeout=0, skipped=0, t=0.0)
INFLIGHT = [0]
TARGET = [0.0]
MAX_INFLIGHT = 150   # cap on pending requests. Above it, do not send; count as skipped


def bump(k, dt):
    with LOCK:
        ST[k] += 1
        ST["t"] += dt
        INFLIGHT[0] -= 1


def req(url, bad, i):
    t0 = time.time()
    try:
        if MODE == "report":
            r = urllib.request.Request(url + "/api/v1/report")
        elif i % 3 == 0 or bad:
            body = json.dumps({"delivery_memo": BAD_MEMO if bad else GOOD_MEMO}).encode()
            r = urllib.request.Request(url + "/api/v1/orders", data=body, method="POST",
                                       headers={"Content-Type": "application/json",
                                                "X-Channel": "partner-b" if bad else "own"})
        else:
            r = urllib.request.Request(url + "/api/v1/products")
        urllib.request.urlopen(r, timeout=15).read()
        bump("ok", time.time() - t0)
    except urllib.error.HTTPError as e:
        if bad and e.code == 400:   # rejection the scenario intends (partner B format -> 400)
            with LOCK:
                ST["exp400"] += 1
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
    ap.add_argument("--url", default="http://127.0.0.1:8080")
    ap.add_argument("--rps", type=float, default=10)
    ap.add_argument("--bad-every", type=int, default=0)
    ap.add_argument("--seconds", type=int, default=0, help="0 = run forever")
    ap.add_argument("--mode", choices=["orders", "report"], default="orders")
    a = ap.parse_args()
    MODE = a.mode
    TARGET[0] = a.rps
    d = os.environ.get("LOGS_DIRECTORY")
    out = open(os.path.join(d.split(":")[0], "load.log"), "a") if d else sys.stdout
    threading.Thread(target=reporter, args=(out,), daemon=True).start()
    t0 = time.time()
    end = t0 + a.seconds if a.seconds else None
    i = 0
    while end is None or time.time() < end:
        i += 1
        bad = a.bad_every > 0 and i % a.bad_every == 0
        with LOCK:
            room = INFLIGHT[0] < MAX_INFLIGHT
            if room:
                ST["sent"] += 1
                INFLIGHT[0] += 1
            else:
                ST["skipped"] += 1
        if room:
            threading.Thread(target=req, args=(a.url, bad, i), daemon=True).start()
        # Send on schedule (t0 + i/rps). If behind, catch up without sleeping
        delay = t0 + i / a.rps - time.time()
        if delay > 0:
            time.sleep(delay)
PYEOF

  cat > "$APP_DIR/batch_job.sh" <<'SHEOF'
#!/usr/bin/env bash
# SE-TS-001 lab batch job (for training)
# Copies 20 MiB (20,971,520 bytes) in BLOCK_SIZE chunks and logs each run.
# Write time is until the page cache; time to persist to disk (fsync) is not included.
set -u
TOTAL=20971520
BS="${BLOCK_SIZE:-1048576}"
OUT="${STATE_DIRECTORY:-/tmp}/batch.out"
LOG="${LOGS_DIRECTORY:-/tmp}/batch.log"
if (( TOTAL % BS != 0 )); then
  echo "epoch=$(date +%s) status=config_error block_size=$BS (must divide 20971520)" >> "$LOG"; exit 1
fi
while true; do
  start=$(date +%s.%N)
  dd if=/dev/zero of="$OUT" bs="$BS" count=$(( TOTAL / BS )) status=none
  rc=$?
  end=$(date +%s.%N)
  size=$(stat -c %s "$OUT" 2>/dev/null || echo 0)
  st=ok; [[ $rc -eq 0 && $size -eq $TOTAL ]] || st=fail
  printf 'epoch=%s run_seconds=%.3f block_size=%s bytes=%s status=%s\n' \
    "$(date +%s)" "$(awk -v a="$start" -v b="$end" 'BEGIN{print b-a}')" "$BS" "$size" "$st" >> "$LOG"
  sleep 1
done
SHEOF
  chmod 755 "$APP_DIR/batch_job.sh"
}

write_units() {
  cat > "$UNIT_DIR/se-ts-order-api.service" <<EOF
[Unit]
Description=SE-TS-001 lab order API (training only)

[Service]
EnvironmentFile=$ETC_DIR/order-api.env
ExecStart=/usr/bin/python3 \$PYTHON_OPTS $APP_DIR/order_api_lab.py --host 127.0.0.1 --port $PORT --workers \${WORKERS} --pattern \${PATTERN}
DynamicUser=yes
LogsDirectory=se-ts-lab-api
Restart=on-failure
KillMode=control-group
EOF
  cat > "$UNIT_DIR/se-ts-load.service" <<EOF
[Unit]
Description=SE-TS-001 lab load generator (training only)
After=se-ts-order-api.service

[Service]
EnvironmentFile=$ETC_DIR/load.env
ExecStart=/usr/bin/python3 $APP_DIR/load_lab.py --url $BASE_URL \$LOAD_ARGS
DynamicUser=yes
LogsDirectory=se-ts-lab-load
Restart=on-failure
EOF
  cat > "$UNIT_DIR/se-ts-batch.service" <<EOF
[Unit]
Description=SE-TS-001 lab nightly batch (training only)

[Service]
EnvironmentFile=$ETC_DIR/batch.env
ExecStart=$APP_DIR/batch_job.sh
DynamicUser=yes
StateDirectory=se-ts-lab-batch
LogsDirectory=se-ts-lab-batch
Restart=on-failure
EOF
  systemctl daemon-reload
}

# Normal load: labs 1, 2 and 4 use the same target RPS; in the incident only the request mix changes.
write_baseline_config() {
  mkdir -p "$ETC_DIR"; touch "$ETC_DIR/$MARK"
  cat > "$ETC_DIR/order-api.env" <<'EOF'
# Order API run settings (after a change: systemctl restart se-ts-order-api)
WORKERS=4
PATTERN=fixed
# -X perf: show Python function names in perf (Python 3.12 or later)
PYTHON_OPTS=-X perf
EOF
  cat > "$ETC_DIR/load.env" <<'EOF'
# Load settings (do not change during the lab)
LOAD_ARGS=--mode orders --rps 20 --bad-every 0
EOF
  cat > "$ETC_DIR/batch.env" <<'EOF'
# Batch job settings (after a change: systemctl restart se-ts-batch)
# BLOCK_SIZE must divide 20971520 (20 MiB) evenly.
BLOCK_SIZE=1048576
EOF
}

remove_lab_dropins() {
  # Remove only the drop-ins of the lab service (se-ts-order-api) that the lab created, plus the set-property CPUQuota file.
  # Do not use systemctl revert (it removes every drop-in of that service).
  local d f left
  if [[ ! -L $DROPIN_DIR ]] && lab_owned_dropin "$DROPIN_FILE"; then rm -f "$DROPIN_FILE"; fi
  for d in "${CTRL_DIRS[@]}"; do
    [[ -L $d || -L $d/se-ts-order-api.service.d ]] && continue
    f="$d/se-ts-order-api.service.d/50-CPUQuota.conf"
    setprop_cpuquota_file "$f" && rm -f "$f"
    rmdir "$d/se-ts-order-api.service.d" 2>/dev/null || true
  done
  [[ -d $DROPIN_DIR && ! -L $DROPIN_DIR ]] && rmdir "$DROPIN_DIR" 2>/dev/null || true
  for d in "$DROPIN_DIR" "${CTRL_DIRS[@]/%//se-ts-order-api.service.d}"; do
    if [[ -d $d ]]; then
      left=$(find "$d" -mindepth 1 -maxdepth 1 2>/dev/null | tr '\n' ' ')
      [[ -n $left ]] && c_ylw "  [lab] Left your own drop-ins in place: $left"
    fi
  done
  return 0
}

allowed_unit() { local u; for u in "${UNITS[@]}"; do [[ $1 == "$UNIT_DIR/$u.service" ]] && return 0; done; return 1; }
allowed_log()  { local n; for n in "${LOGNAMES[@]}"; do [[ $1 == "$n" ]] && return 0; done; return 1; }

# shellcheck disable=SC2120  # called with keep-state from the setup failure trap
cleanup_assets() {
  # From the manifest, remove only paths the lab can create and that carry the lab marker.
  # $1 == keep-state keeps the install record (STATE_DIR) (preserves the record when setup fails)
  local keep="${1:-}" kind path u n
  [[ -f $STATE_DIR/manifest ]] || return 0
  for u in "${UNITS[@]}"; do systemctl stop "$u.service" >/dev/null 2>&1 || true; done
  remove_lab_dropins
  while read -r kind path; do
    case $kind in
      unit)
        if ! allowed_unit "$path" || [[ -L $path ]]; then c_ylw "  [lab] Does not match the record, skipped: $kind $path"; continue; fi
        [[ -e $path ]] || continue
        if ! grep -q "$LAB_TAG" "$path"; then c_ylw "  [lab] No lab tag, not removed: $path"; continue; fi
        u=$(basename "$path")
        systemctl disable "$u" >/dev/null 2>&1 || true
        rm -f "$path"
        systemctl reset-failed "$u" >/dev/null 2>&1 || true ;;
      logname)
        n=$path
        if ! allowed_log "$n"; then c_ylw "  [lab] Does not match the record, skipped: $kind $n"; continue; fi
        rm -rf "${LOG_ROOT:?}/private/$n" "${LIB_ROOT:?}/private/$n"
        [[ -L $LOG_ROOT/$n ]] && rm -f "$LOG_ROOT/$n"
        [[ -L $LIB_ROOT/$n ]] && rm -f "$LIB_ROOT/$n"
        [[ -d $LOG_ROOT/$n && ! -L $LOG_ROOT/$n ]] && rm -rf "${LOG_ROOT:?}/$n"
        [[ -d $LIB_ROOT/$n && ! -L $LIB_ROOT/$n ]] && rm -rf "${LIB_ROOT:?}/$n" ;;
      dir)
        case $path in "$APP_DIR"|"$ETC_DIR"|"$STATE_DIR") ;; *) c_ylw "  [lab] Does not match the record, skipped: $kind $path"; continue ;; esac
        [[ $path == "$STATE_DIR" ]] && continue          # install record is handled last
        [[ -L $path ]] && { c_ylw "  [lab] Symlink, not removed: $path"; continue; }
        [[ -f $path/$MARK ]] && rm -rf "$path" ;;
      *) c_ylw "  [lab] Unknown record: $kind $path" ;;
    esac
  done < <(tac "$STATE_DIR/manifest")
  systemctl daemon-reload
  if [[ $keep != keep-state && -f $STATE_DIR/$MARK && ! -L $STATE_DIR ]]; then rm -rf "$STATE_DIR"; fi
}

# Reference tolerance: if one report request takes BENCH_MAX s or less (median),
# 4 workers handle 45 per second with enough headroom (see Evidence v0.5).
BENCH_MAX=0.045
cpu_bench() {
  python3 -X perf -c 'import time,statistics
t=[]
for _ in range(15):
    a=time.perf_counter(); sum(i*i for i in range(600000)); t.append(time.perf_counter()-a)
print(f"{statistics.median(t):.4f}")' 2>/dev/null || python3 -c 'import time;a=time.perf_counter();sum(i*i for i in range(600000));print(f"{time.perf_counter()-a:.4f}")'
}

bench_note() {   # warn if the VM is slower than the reference
  local b; b=$(cat "$STATE_DIR/cpu_bench" 2>/dev/null || true)
  [[ -n $b ]] || return 0
  if awk -v b="$b" -v m="$BENCH_MAX" 'BEGIN{exit !(b>m)}'; then
    c_ylw "[lab] One report request takes ${b} s on this VM, slower than the reference (${BENCH_MAX} s or less). Labs 2 and 4 may miss the load criteria even with the right fix. Use a VM with a faster CPU or more vCPUs."
  fi
}

setup() {
  local u n
  need_root setup
  detect_os
  if installed; then info "Already installed."; return 0; fi
  n=$(nproc)
  if (( n < 4 )) && [[ ${SE_TS_ALLOW_SMALL:-} != 1 ]]; then
    die "This VM has ${n} vCPU. Labs 2 and 4 are tuned for 4 vCPU and may miss the response criteria even with the right fix. Give the VM 4 vCPU and run again. (To continue anyway: sudo SE_TS_ALLOW_SMALL=1 bash lab.sh setup)"
  fi
  [[ $OS_TARGET == yes ]] || c_ylw "[lab] This OS version is not a target (${OS_PRETTY}). Continuing."
  preflight
  mkdir -p "$STATE_DIR"; touch "$STATE_DIR/$MARK"
  # Keep and append to records from earlier install attempts (manifest, package changes)
  [[ -f $STATE_DIR/manifest ]] || : > "$STATE_DIR/manifest"
  # If install fails partway, remove the lab assets created so far (packages stay)
  # shellcheck disable=SC2154
  trap 'rc=$?; if [[ $rc -ne 0 ]]; then c_red "[lab] Error during install (code $rc). Removing created assets; the record stays in $STATE_DIR."; cleanup_assets keep-state || true; echo "rc=$rc date=$(date -Is)" >> "$STATE_DIR/setup-failed"; c_ylw "[lab] To remove the record too: sudo bash $0 cleanup"; fi' EXIT
  grep -qx "dir $STATE_DIR" "$STATE_DIR/manifest" || manifest_add dir "$STATE_DIR"
  pkg_snapshot > "$STATE_DIR/pkgs.before"
  install_packages
  pkg_snapshot > "$STATE_DIR/pkgs.after"
  comm -13 "$STATE_DIR/pkgs.before" "$STATE_DIR/pkgs.after" >> "$STATE_DIR/pkgs.changed" || true
  grep -qx "dir $APP_DIR" "$STATE_DIR/manifest" || manifest_add dir "$APP_DIR"; write_app
  grep -qx "dir $ETC_DIR" "$STATE_DIR/manifest" || manifest_add dir "$ETC_DIR"; write_baseline_config
  for u in "${UNITS[@]}"; do grep -qx "unit $UNIT_DIR/$u.service" "$STATE_DIR/manifest" || manifest_add unit "$UNIT_DIR/$u.service"; done
  for n in "${LOGNAMES[@]}"; do grep -qx "logname $n" "$STATE_DIR/manifest" || manifest_add logname "$n"; done
  write_units
  trap - EXIT
  echo "version=$LAB_VERSION os=$OS_FAMILY date=$(date -Is)" > "$STATE_DIR/installed"
  rm -f "$STATE_DIR/setup-failed"
  c_grn "[lab] Install complete."
  cpu_bench > "$STATE_DIR/cpu_bench" || true
  info "Time for one report request (median): $(cat "$STATE_DIR/cpu_bench") s (reference ${BENCH_MAX} s or less)"
  bench_note
  info "Packages newly installed or changed by this install: $(wc -l < "$STATE_DIR/pkgs.changed") (list: $STATE_DIR/pkgs.changed)"
  info "cleanup does not remove packages. To get the VM fully back, restore your snapshot."
}

# ---------------------------------------------------------------- scenarios
stop_all() {
  systemctl stop "${UNITS[@]/%/.service}" >/dev/null 2>&1 || true
  remove_lab_dropins   # remove only the lab drop-in and the set-property CPUQuota file (no revert)
  systemctl daemon-reload
}

truncate_logs() {
  local f
  for f in "$API_LOG" "$LOAD_LOG" "$BATCH_LOG"; do [[ -f $f ]] && : > "$f"; done
  return 0
}

reset() {
  need_root reset
  installed || die "Not installed."
  assert_lab_owned
  stop_all
  write_baseline_config
  write_units
  truncate_logs
  rm -f "$STATE_DIR/current"
  c_grn "[lab] Back to the normal state (all lab services stopped)."
}

start() {
  local n="${1:-}"
  [[ $n =~ ^[1-4]$ ]] || die "Give a lab number (1-4): sudo bash $0 start 1"
  need_root start
  installed || setup
  assert_lab_owned
  stop_all
  write_baseline_config
  write_units
  truncate_logs
  case $n in
    1)
      sed -i 's/^PATTERN=.*/PATTERN=v2.14.0/' "$ETC_DIR/order-api.env"
      echo 'LOAD_ARGS=--mode orders --rps 20 --bad-every 10' > "$ETC_DIR/load.env"
      systemctl start se-ts-order-api se-ts-load
      MSG="Users report that the order page is slow. Product lookup and order creation are both slow."
      ;;
    2)
      sed -i 's/^WORKERS=.*/WORKERS=1/' "$ETC_DIR/order-api.env"
      echo 'LOAD_ARGS=--mode report --rps 45' > "$ETC_DIR/load.env"
      systemctl start se-ts-order-api se-ts-load
      MSG="Users report that the report API is slow. Server CPU usage on the monitoring dashboard looks low."
      ;;
    3)
      sed -i 's/^BLOCK_SIZE=.*/BLOCK_SIZE=1/' "$ETC_DIR/batch.env"
      systemctl start se-ts-order-api se-ts-load se-ts-batch
      MSG="A batch job is reported to take far longer than usual."
      ;;
    4)
      mkdir -p "$DROPIN_DIR"
      printf '# %s — lab 4 incident setting\n[Service]\nCPUQuota=50%%\n' "$LAB_TAG" > "$DROPIN_FILE"
      echo 'LOAD_ARGS=--mode report --rps 45' > "$ETC_DIR/load.env"
      systemctl daemon-reload
      systemctl start se-ts-order-api se-ts-load
      MSG="Users report that the service is slow. Overall server CPU looks like it has headroom."
      ;;
  esac
  echo "$n" > "$STATE_DIR/current"
  echo
  c_ylw "== Lab $n started =="
  echo "$MSG"
  echo "App: $BASE_URL"
  echo "Logs: $API_LOG  /  load results: $LOAD_LOG$([[ $n == 3 ]] && echo "  /  batch: $BATCH_LOG")"
  echo "Collect evidence, find the cause, apply a fix, then:  sudo bash $0 check $n"
  echo "(Wait 20-30 s for the symptoms to fully show)"
}

# ---------------------------------------------------------------- self-check
pass=0; fail=0
ok()   { c_grn "  [PASS] $*"; pass=$((pass+1)); }
ng()   { c_red "  [FAIL] $*"; fail=$((fail+1)); }
note() { c_ylw "  [NOTE] $*"; }
lt()   { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a<b)}'; }

quota_ok() {
  # Success if the systemd value (500ms, 4s, 1.500000s, infinity) is 1 core (1s) or more. Empty or unknown values fail
  local q="$1"
  [[ $q == infinity ]] && return 0
  [[ $q =~ ^[0-9]+(\.[0-9]+)?(us|ms|s)$ ]] || return 1
  awk -v q="$q" 'BEGIN{ v=q+0; if (q ~ /ms$/) v=v/1000; else if (q ~ /us$/) v=v/1000000; exit !(v>=1) }'
}

# Of N requests, how many had "expected status + under limit s", and the slowest time
probe() {
  local method="$1" path="$2" expect="$3" limit="$4" n="${5:-10}" data="${6:-}" good=0 worst=0 out code t i
  for i in $(seq "$n"); do
    # Stop early if the bar (n-1 requests) can no longer be reached
    (( good + n - i + 1 >= n - 1 )) || break
    if [[ $method == POST ]]; then
      out=$(curl -s -o /dev/null --max-time 3 -w '%{http_code} %{time_total}' -H 'Content-Type: application/json' \
            -H 'X-Channel: lab-check' -d "$data" "$BASE_URL$path" || true)
    else
      out=$(curl -s -o /dev/null --max-time 3 -w '%{http_code} %{time_total}' "$BASE_URL$path" || true)
    fi
    code=${out%% *}; t=${out##* }; [[ $t =~ ^[0-9.]+$ ]] || t=3
    [[ $code == "$expect" ]] && lt "$t" "$limit" && good=$((good+1))
    [[ $code == "$expect" ]] || t=3
    lt "$worst" "$t" && worst=$t
    sleep 0.2
  done
  echo "$good $worst"
}

check_probe() {
  # check_probe label METHOD PATH expected-code limit-s [data]
  local label="$1" r good worst
  r=$(probe "$2" "$3" "$4" "$5" 10 "${6:-}"); good=${r% *}; worst=${r#* }
  if [[ $good -ge 9 ]]; then ok "$label: ${good} of 10 returned $4 in under ${5} s (slowest ${worst}s)"
  else ng "$label: below the bar (9 of 10 must return $4 in under ${5} s): ${good} OK, slowest ${worst}s (3s = timeout)"; fi
}

main_pid() { systemctl show -p MainPID --value "$1" 2>/dev/null || echo 0; }
running_cmdline() { local p; p=$(main_pid "$1"); [[ $p -gt 0 ]] && tr '\0' ' ' < "/proc/$p/cmdline"; }

# Load settings per lab (must not change)
expected_load_args() {
  case $1 in
    1) echo "--mode orders --rps 20 --bad-every 10" ;;
    3) echo "--mode orders --rps 20 --bad-every 0" ;;
    2|4) echo "--mode report --rps 45" ;;
  esac
}

# Judge one load log line (separate for unit tests). Args: line, expected rejection ratio (0-1)
# Output: "OK details" or "NG details"
# Criteria (tolerances set on the 4 vCPU reference environment)
#  1) offered >= target x window x 0.9 : the load generator really produced the target rate
#  2) sent    >= offered x 0.98        : backed-up, unsent requests (skipped) are 2% or less
#  3) done    >= sent x 0.9            : responses finished for what was sent (window edge tolerance)
#  4) error+timeout <= done x 0.02
#  5) normal response ratio: ok >= done x (1-expected-0.05), rejected <= done x (expected+0.05)
#  6) inflight <= 1 s worth of target  : pending responses are not piling up
judge_load_line() {
  # Args: line, expected rejection ratio (0-1) [scenario target per second]
  awk -v line="$1" -v rexp="$2" -v want="${3:-}" 'BEGIN{
    n=split(line, f, " "); for(i=1;i<=n;i++){ split(f[i], kv, "="); v[kv[1]]=kv[2] }
    m=split("target_rps window_s offered sent ok rejected exp400 error timeout skipped inflight", req, " ")
    for (i=1;i<=m;i++) if (!(req[i] in v)) miss=1   # check before reading (reading creates the key in awk)
    tr=v["target_rps"]+0; w=v["window_s"]+0; off=v["offered"]+0; se=v["sent"]+0; ok=v["ok"]+0
    rj=v["rejected"]+0; e4=v["exp400"]+0; er=v["error"]+0; to=v["timeout"]+0; sk=v["skipped"]+0; inf=v["inflight"]+0
    done=ok+rj+er+to
    msg=sprintf("target %g/s x %.0fs = %.0f, should send %d, sent %d, done %d (ok %d, rejected %d [intended 400: %d], error %d, timeout %d), not sent %d, pending %d", tr, w, tr*w, off, se, done, ok, rj, e4, er, to, sk, inf)
    why=""
    if (miss || tr<=0) why=why " bad log format;"
    else {
      if (want != "" && tr != want+0) why=why " logged target rate differs from the lab setting (" want "/s);"
      if (w < 9 || w > 11) why=why " window is not 10 s;"
      if (off < tr*w*0.9) why=why " target rate not reached;"
      if (se < off*0.98) why=why " many requests backed up and not sent;"
      if (done < se*0.9) why=why " most sent requests did not finish;"
      if (er+to > done*0.02) why=why " too many errors or timeouts;"
      if (ok < done*(1-rexp-0.05)) why=why " too few normal responses;"
      if (rj > done*(rexp+0.05)) why=why " too many rejections;"
      if (rexp > 0 && e4 < done*(rexp-0.05)) why=why " too few intended rejections (400);"
      if (rj-e4 > done*0.02) why=why " too many unexpected 4xx;"
      if (inf > tr) why=why " pending responses are piling up;"
    }
    if (why=="") print "OK " msg; else print "NG " msg " →" why
  }'
}

check_load_health() {
  # PASS only if two consecutive new 10 s windows after the fix both meet the criteria.
  # While the backlog drains right after the fix (settling), wait up to LOAD_SETTLE_S s (default 180).
  local n="$1" want got rexp t0 lines r i a b ra rb deadline
  want=$(expected_load_args "$n")
  got=$(sed -n 's/^LOAD_ARGS=//p' "$ETC_DIR/load.env" 2>/dev/null | tail -1)
  if [[ $got != "$want" ]]; then ng "Load settings were changed (expected: $want / now: ${got:-none}). Sending fewer requests is not a fix"; return; fi
  # The running load generator's arguments must match too (catches reverting only the file)
  local cmd wrps
  cmd=$(running_cmdline se-ts-load || true); cmd=" ${cmd% } "
  if [[ $cmd != *" $want "* ]]; then ng "The running load generator's arguments differ from the lab setting (expected: $want / running: ${cmd:- none }). If you changed them, revert and restart se-ts-load"; return; fi
  [[ $want =~ --rps\ ([0-9.]+) ]] && wrps=${BASH_REMATCH[1]}
  rexp=0; [[ $want =~ --bad-every\ ([1-9][0-9]*) ]] && rexp=$(awk -v k="${BASH_REMATCH[1]}" 'BEGIN{print 1/k}')
  t0=$(date +%s); deadline=$((t0 + ${LOAD_SETTLE_S:-180}))
  a=""; b=""; ra=""; rb=""
  for ((i = 0; i < ${LOAD_SETTLE_S:-180} + 25; i++)); do
    lines=$(awk -v t="$t0" -F'[= ]' '$1=="epoch" && $2>t' "$LOAD_LOG" 2>/dev/null | tail -2 || true)
    if [[ $(grep -c . <<< "$lines") -ge 2 ]]; then
      a=$(sed -n 1p <<< "$lines"); b=$(sed -n 2p <<< "$lines")
      ra=$(judge_load_line "$a" "$rexp" "$wrps"); rb=$(judge_load_line "$b" "$rexp" "$wrps")
      [[ $ra == OK* && $rb == OK* ]] && break
      (( $(date +%s) >= deadline )) && break
    fi
    sleep 1
  done
  if [[ -z $b ]]; then ng "No new records from the load generator (the load may have stopped, $LOAD_LOG)"; return; fi
  i=0
  for r in "$ra" "$rb"; do
    i=$((i+1))
    if [[ $r == OK* ]]; then ok "Load window $i OK: ${r#OK }"; else ng "Load window $i not OK: ${r#NG }"; fi
  done
}

cgroup_path() { echo "/sys/fs/cgroup$(systemctl show -p ControlGroup --value se-ts-order-api 2>/dev/null)"; }
cpu_stat() { awk -v k="$2" '$1==k{print $2}' "$1/cpu.stat" 2>/dev/null || true; }

check() {
  local n="${1:-}" cur
  [[ $n =~ ^[1-4]$ ]] || die "Give a lab number (1-4): sudo bash $0 check 1"
  need_root check
  installed || die "Not installed. First run: sudo bash $0 start $n"
  cur=$(cat "$STATE_DIR/current" 2>/dev/null || true)
  [[ $cur == "$n" ]] || die "The lab in progress is '${cur:-none}'. To grade lab $n, first run: sudo bash $0 start $n"
  pass=0; fail=0
  echo "== Lab $n self-check (about 40 s to 3 min) =="
  systemctl is-active --quiet se-ts-order-api && ok "Order API service running" \
    || ng "The order API service is stopped (stopping the service is not a fix)"
  if grep -qx 'LOAD_ARGS=.*' "$ETC_DIR/load.env" && systemctl is-active --quiet se-ts-load; then
    ok "Load generator running"
  else ng "The load generator is stopped (cutting off requests is not a fix)"; fi
  local cmd
  cmd=$(running_cmdline se-ts-order-api || true)
  case $n in
    1)
      if [[ $cmd == *"--pattern fixed"* ]]; then ok "The running API uses the fixed validation logic (fixed)"
      elif [[ $cmd == *"--pattern none"* ]]; then ng "Input validation is turned off (none). The symptom goes away, but removing validation is a risky fix"
      else ng "The running API still uses the problem validation logic (did you change the setting without a restart?)"; fi
      check_load_health "$n"
      check_probe "Product lookup" GET /api/v1/products 200 0.5
      check_probe "Normal order creation" POST /api/v1/orders 201 0.5 '{"delivery_memo":"Please leave it at the door"}'
      check_probe "Handling time for partner B format input" POST /api/v1/orders 400 0.5 '{"delivery_memo":"LeaveAtReceptionIfNoAnswer#B1029"}'
      note "Partner B orders now get a fast 400 (rejected). The CPU problem is solved, but whether to accept these orders is still a business decision."
      ;;
    2)
      local w
      w=$(pgrep -P "$(main_pid se-ts-order-api)" 2>/dev/null | wc -l || true)
      if [[ $w -ge 2 ]]; then ok "API worker processes running: ${w}"
      else ng "API worker processes running: ${w} (did you change the setting without a restart?)"; fi
      check_load_health "$n"
      check_probe "Report API" GET /api/v1/report 200 1.0
      check_probe "Product lookup" GET /api/v1/products 200 0.5
      ;;
    3)
      if systemctl is-active --quiet se-ts-batch; then ok "Batch job running"
      else ng "The batch job is stopped (turning the job off is not a fix)"; fi
      local t0 line rs bs by st
      t0=$(date +%s); line=""
      for _ in $(seq 20); do   # wait for one batch run that finishes after the check starts (up to 20 s)
        line=$(awk -v t="$t0" -F'[= ]' '$1=="epoch" && $2>t' "$BATCH_LOG" 2>/dev/null | tail -1 || true)
        [[ -n $line ]] && break; sleep 1
      done
      if [[ -z $line ]]; then ng "No batch run finished within 20 s (still slow, or stopped)"
      else
        rs=$(sed -n 's/.*run_seconds=\([0-9.]*\).*/\1/p' <<< "$line")
        bs=$(sed -n 's/.*block_size=\([0-9]*\).*/\1/p' <<< "$line")
        by=$(sed -n 's/.*bytes=\([0-9]*\).*/\1/p' <<< "$line")
        st=$(sed -n 's/.*status=\([a-z_]*\).*/\1/p' <<< "$line")
        if [[ $st == ok && $by == 20971520 ]]; then ok "One batch run completed normally (20,971,520 bytes)"
        else ng "Batch result is not normal (status=${st:-?}, bytes=${by:-?})"; fi
        if lt "$rs" 1; then ok "One batch run took ${rs} s (bar: under 1 s, block_size=${bs})"
        else ng "One batch run took ${rs} s, still slow (block_size=${bs})"; fi
      fi
      check_load_health "$n"
      check_probe "Product lookup" GET /api/v1/products 200 0.5
      check_probe "Normal order creation" POST /api/v1/orders 201 0.5 '{"delivery_memo":"Please leave it at the door"}'
      ;;
    4)
      local q cg p1 t1 p2 t2 dp dt
      q=$(systemctl show se-ts-order-api -p CPUQuotaPerSecUSec --value 2>/dev/null || true)
      if quota_ok "$q"; then ok "CPU quota ${q} (1 core or more)"
      else ng "CPU quota is '${q:-unreadable}' (under 1 core, or could not read it)"; fi
      cg=$(cgroup_path)
      local mx
      mx=$(cat "$cg/cpu.max" 2>/dev/null || true)
      if [[ $mx == max* ]] || awk -v m="$mx" 'BEGIN{split(m,a," "); exit !(a[2]>0 && a[1]/a[2]>=1)}'; then
        ok "Effective cgroup quota cpu.max='${mx}' (1 core or more, or no limit)"
      else ng "Effective cgroup quota cpu.max='${mx:-unreadable}'. The limit actually applied is still under 1 core (check restart and daemon-reload)"; fi
      p1=$(cpu_stat "$cg" nr_periods); t1=$(cpu_stat "$cg" nr_throttled)
      sleep 5
      p2=$(cpu_stat "$cg" nr_periods); t2=$(cpu_stat "$cg" nr_throttled)
      if [[ -n $p1 && -n $p2 && -n $t1 && -n $t2 ]]; then
        dp=$((p2 - p1)); dt=$((t2 - t1))
        if [[ $dp -eq 0 ]] || (( dt * 10 < dp )); then ok "Throttled ${dt} times in ${dp} periods over the last 5 s (under 10%)"
        else ng "Throttled ${dt} times in ${dp} periods over the last 5 s, still hitting the quota"; fi
      elif [[ -r $cg/cpu.max ]] && [[ $(cut -d' ' -f1 "$cg/cpu.max") == max ]]; then
        ok "cgroup cpu.max: no limit"
      else ng "Could not read cgroup cpu.stat ($cg)"; fi
      check_load_health "$n"
      check_probe "Report API" GET /api/v1/report 200 1.0
      ;;
  esac
  echo "lab $n $(date -Is) pass=$pass fail=$fail" >> "$STATE_DIR/results"
  echo
  if [[ $fail -eq 0 ]]; then
    success_banner "$n"
    echo "  ($pass checks passed) Grade your explanation of the cause with the answer key. Before the next lab: sudo bash $0 reset"
    local done_all=1 k
    for k in 1 2 3 4; do grep -q "^lab $k .* fail=0$" "$STATE_DIR/results" || done_all=0; done
    [[ $done_all -eq 1 ]] && all_done_banner
    return 0
  fi
  c_red "Result: not solved yet ($fail checks failed)."
  if [[ $n == 2 || $n == 4 ]]; then
    echo "  Note: right after changing a setting without a restart, backed-up requests may remain. Run check again in 1-2 minutes (check already waited up to 3 minutes)."
    bench_note
  fi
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

all_done_banner() {
  echo
  c_grn "  ============================================================"
  c_grn "   Success!!  All 4 labs solved."
  c_grn "   Clean up: sudo bash restore.sh, then restore your VM snapshot."
  c_grn "  ============================================================"
}

status() {
  local u
  detect_os
  echo "OS: $OS_PRETTY (family=$OS_FAMILY, target version=$OS_TARGET; acceptance status: see Evidence)"
  if installed; then echo "Installed: $(cat "$STATE_DIR/installed")"; else echo "Installed: no"; fi
  echo "Lab in progress: $(cat "$STATE_DIR/current" 2>/dev/null || echo none)"
  echo "Time for one report request: $(cat "$STATE_DIR/cpu_bench" 2>/dev/null || echo not measured) s (reference ${BENCH_MAX} s or less)"
  for u in "${UNITS[@]}"; do printf '  %-18s %s\n' "$u" "$(systemctl is-active "$u" 2>/dev/null || true)"; done
}

cleanup() {
  need_root cleanup
  detect_os
  local yes="${1:-}"
  if ! installed; then
    if [[ -f $STATE_DIR/manifest && -f $STATE_DIR/$MARK ]]; then
      c_ylw "[lab] Found an unfinished install. Removing only the recorded assets."
    else
      die "No install record from this lab. Nothing to remove."
    fi
  fi
  echo "Removing only these assets created by this lab (install record: $STATE_DIR/manifest):"
  sed 's/^/  - /' "$STATE_DIR/manifest"
  echo "Not removed: installed or upgraded packages (list saved as $PKG_REC_DIR/se-ts-lab-pkgs.changed.<time>.txt), drop-ins you created yourself"
  echo "To get the VM fully back to its state before the labs, restore your VM snapshot after this."
  if [[ $yes != "-y" ]]; then
    read -r -p "Continue? [y/N] " ans
    [[ $ans == y || $ans == Y ]] || { echo "Cancelled."; exit 0; }
  fi
  local rec
  if [[ -s $STATE_DIR/pkgs.changed ]]; then
    rec="$PKG_REC_DIR/se-ts-lab-pkgs.changed.$(date +%Y%m%d-%H%M%S).txt"
    [[ -e $rec ]] && rec="${rec%.txt}.$$.txt"          # never overwrite an earlier record
    cp "$STATE_DIR/pkgs.changed" "$rec" && info "Saved the package change list to $rec"
  fi
  cleanup_assets
  c_grn "[lab] Lab assets removed. Packages were left as they are."
}

usage() {
  sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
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
    *)       usage; exit 2 ;;
  esac
fi
