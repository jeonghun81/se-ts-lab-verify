#!/usr/bin/env bash
# =============================================================================
# SE-TS-003 lab "Disk I/O Waits: The App Freezes While the CPU Is Idle"
#
#   sudo bash lab.sh setup        # install packages and the lab app (after a conflict check)
#   sudo bash lab.sh start 1      # start the lab 1 incident (runs setup first if needed)
#   sudo bash lab.sh check 1      # self-check: is the fix right? (exit 0 solved, 1 not yet, 2 usage error)
#   sudo bash lab.sh volume       # the data volume's "console" (tier, latency, change history)
#   sudo bash lab.sh volume tier NAME   # change the volume tier (economy, standard, premium)
#   sudo bash lab.sh reset        # stop lab services, restore the normal config (keeps the install)
#   sudo bash lab.sh status       # current state
#   sudo bash lab.sh cleanup      # remove only the files, services and volume this lab created (packages stay)
#
# OS     : Rocky Linux 10 (RHEL family, reference) / Ubuntu 26.04 LTS (Debian family)
# Caution: run on a dedicated lab VM only. Take a VM snapshot before you start.
#          The data volume is an emulated disk (kernel module scsi_debug) kept in RAM.
#          cleanup removes only lab assets; installed or upgraded packages stay.
#          The app listens on 127.0.0.1:8083 only and firewall settings are not changed.
# Version: en-0.1 (2026-12-10). Reference: Rocky Linux 10.3, 4 vCPU, 4 GB RAM. Acceptance results: see Evidence
#          Ubuntu 26.04 support is still being verified
# =============================================================================
set -euo pipefail

LAB_ID="SE-TS-003"
LAB_VERSION="en-0.1"
APP_DIR=/opt/se-ts-lab-003
ETC_DIR=/etc/se-ts-lab-003
STATE_DIR=/var/lib/se-ts-lab-003
UNIT_DIR=/etc/systemd/system
LAB_USER=se-ts-lab-003
UNITS=(se-ts-003-api se-ts-003-load se-ts-003-backup)
TIMER=se-ts-003-backup.timer
LOGNAMES=(se-ts-003-api se-ts-003-load se-ts-003-backup)
API_LOG=/var/log/se-ts-003-api/access.log
LOAD_LOG=/var/log/se-ts-003-load/load.log
BACKUP_LOG=/var/log/se-ts-003-backup/backup.log
MARK=".se-ts-lab-003-owned"
LOG_ROOT=/var/log
LIB_ROOT=/var/lib
PKG_REC_DIR=/root
CG_ROOT=/sys/fs/cgroup
MEMINFO=/proc/meminfo
PORT=8083
BASE_URL="http://127.0.0.1:${PORT}"
LAB_TAG="SE-TS-003 lab"
# data volume (emulated disk)
VOL_MNT=/srv/se-ts-lab-003
DATA_DIR=$VOL_MNT/orders
CATALOG_DIR=$VOL_MNT/catalog
VOL_SIZE_MB=1024
VOL_MAX_SECTORS_KB=${VOL_MAX_SECTORS_KB:-128}
VOL_NR_REQUESTS=${VOL_NR_REQUESTS:-256}
VOL_SCHED=${VOL_SCHED:-mq-deadline}
VOL_MAX_QUEUE=${VOL_MAX_QUEUE:-1}
CATALOG_FILES=24                    # 24 x 6 MB of catalog files the backup reads
CATALOG_FILE_MB=6
SD_SYS=/sys/bus/pseudo/drivers/scsi_debug
# tier name and per-request latency in ns (the 'performance' of the emulated volume)
TIER_NS_economy=${TIER_NS_economy:-60000000}
TIER_NS_standard=${TIER_NS_standard:-4000000}
TIER_NS_premium=${TIER_NS_premium:-2000000}
SWAPFILE=$VOL_MNT/swapfile          # lab 3: ops put the swap file on the data volume
SWAP_MB=512
API_DROPIN_DIR="$UNIT_DIR/se-ts-003-api.service.d"
BACKUP_DROPIN_DIR="$UNIT_DIR/se-ts-003-backup.service.d"
API_DROPIN="$API_DROPIN_DIR/40-memory.conf"
INDEX_MB_STD=300
API_MAX_STD=768M
LOAD_ARGS_STD="--rps 20"
P99_MAX=${P99_MAX:-0.5}            # seconds: the response-time goal per 10 s window
MAX_MAX=${MAX_MAX:-1.0}
MIN_MEM_KB=3400000
CTRL_DIRS=(/run/systemd/system.control /etc/systemd/system.control)
PROP_UNITS=(se-ts-003-api.service se-ts-003-backup.service)
UNIT_PATHS=(/etc/systemd/system /run/systemd/system /etc/systemd/system.control /run/systemd/system.control /run/systemd/transient /usr/lib/systemd/system /lib/systemd/system /usr/local/lib/systemd/system)

c_red() { printf '\033[31m%s\033[0m\n' "$*"; }
c_grn() { printf '\033[32m%s\033[0m\n' "$*"; }
c_ylw() { printf '\033[33m%s\033[0m\n' "$*"; }
info()  { printf '[lab] %s\n' "$*"; }
die()   { c_red "[lab] $*"; exit 2; }

need_root() { [[ $EUID -eq 0 ]] || die "root is required: sudo bash $0 $*"; }
installed() { [[ -f $STATE_DIR/installed && -f $STATE_DIR/$MARK ]]; }
all_unit_files() { local u; for u in "${UNITS[@]}"; do echo "$u.service"; done; echo "$TIMER"; }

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
    rocky:10*|ubuntu:26.04*) OS_TARGET=yes ;;
    *) OS_TARGET=no ;;
  esac
  command -v systemctl >/dev/null || die "systemd is required."
}

pkg_snapshot() {
  if [[ $OS_FAMILY == rhel ]]; then rpm -qa --qf '%{NAME} %{VERSION}-%{RELEASE}.%{ARCH}\n' | sort -u
  else dpkg-query -W -f='${db:Status-Abbrev} ${Package} ${Version}\n' | awk '$1=="ii"{print $2, $3}' | sort -u; fi
}

manifest_add() { mkdir -p "$STATE_DIR"; echo "$1 $2" >> "$STATE_DIR/manifest"; }
manifest_once() { grep -qx "$1 $2" "$STATE_DIR/manifest" 2>/dev/null || manifest_add "$1" "$2"; }
port_in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; }
exists() { [[ -e $1 || -L $1 ]]; }
lab_owned_file() { [[ -f $1 && ! -L $1 ]] && grep -q "$LAB_TAG" "$1" 2>/dev/null; }
# made by systemctl set-property on a lab unit? regular file, set-property header, only memory/IO/CPU settings
setprop_file() {
  [[ -f $1 && ! -L $1 ]] || return 1
  grep -q 'set-property' "$1" 2>/dev/null || return 1
  ! grep -vE '^[[:space:]]*(#.*)?$|^\[(Service|Slice)\]$|^(Memory[A-Za-z]*|IO[A-Za-z]*|CPUQuota|CPUWeight|TasksMax)=' "$1" | grep -q .
}

# ---------------------------------------------------------------- judge helpers (unit tested)
# systemd or cgroup size (512M, 1G, 268435456, infinity, max) to bytes. Empty if unknown
to_bytes() {
  awk -v v="$1" 'BEGIN{
    if (v=="infinity" || v=="max") { print "max"; exit }
    if (v !~ /^[0-9]+(\.[0-9]+)?[KMGT]?$/) exit
    n=v+0; u=substr(v, length(v), 1)
    if (u=="K") n*=1024; else if (u=="M") n*=1048576; else if (u=="G") n*=1073741824; else if (u=="T") n*=1099511627776
    printf "%.0f\n", n }'
}
mib() { awk -v b="$1" 'BEGIN{ if (b=="max" || b=="") print b; else printf "%.0fMiB", b/1048576 }'; }

# one load log line: rate, errors and response times. Args: line [target rps]
# output "OK text" / "NG text"
judge_load_line() {
  awk -v line="$1" -v want="${2:-}" -v p99max="$P99_MAX" -v maxmax="$MAX_MAX" 'BEGIN{
    n=split(line, f, " "); for(i=1;i<=n;i++){ split(f[i], kv, "="); v[kv[1]]=kv[2] }
    m=split("target_rps window_s offered sent ok error timeout skipped inflight p50_s p95_s p99_s max_s slow1s", req, " ")
    for (i=1;i<=m;i++) if (!(req[i] in v)) miss=1
    tr=v["target_rps"]+0; w=v["window_s"]+0; off=v["offered"]+0; se=v["sent"]+0; ok=v["ok"]+0
    er=v["error"]+0; to=v["timeout"]+0; sk=v["skipped"]+0; inf=v["inflight"]+0
    p99=v["p99_s"]+0; mx=v["max_s"]+0; sl=v["slow1s"]+0
    done=ok+er+to
    msg=sprintf("%d sent, %d ok, %d errors or timeouts, p50 %ss p95 %ss p99 %ss max %ss, %d over 1 s, %d still waiting", se, ok, er+to, v["p50_s"], v["p95_s"], v["p99_s"], v["max_s"], sl, inf)
    why=""
    if (miss || tr<=0) why=why " wrong log format"
    else {
      if (want != "" && tr != want+0) why=why " logged target rate differs from the lab value (" want "/s)"
      if (w < 9 || w > 11) why=why " window is not 10 s"
      if (off < tr*w*0.9) why=why " below the target rate"
      if (se < off*0.98) why=why " requests not sent (backlog)"
      if (done < se*0.95) why=why " sent requests did not finish in the window"
      if (er+to > 0) why=why " errors or timeouts"
      if (p99 > p99max+0) why=why " p99 over " p99max " s"
      if (mx > maxmax+0) why=why " slowest over " maxmax " s"
      if (sl > 0) why=why " requests over 1 s"
      if (inf > tr) why=why " responses are piling up"
    }
    if (why=="") print "OK " msg; else print "NG " msg " →" why }'
}

# one backup log line (event=end): status=ok, the full catalog, finished within max seconds
judge_backup_line() {
  awk -v line="$1" -v want_mb="${2:-144}" -v max_s="${3:-110}" 'BEGIN{
    n=split(line, f, " "); for(i=1;i<=n;i++){ split(f[i], kv, "="); v[kv[1]]=kv[2] }
    if (v["event"]!="end" || !("status" in v) || !("archive_mb" in v) || !("run_seconds" in v)) { print "NG backup log line has the wrong format"; exit }
    msg=sprintf("archive %sMB to %s in %ss, status=%s", v["archive_mb"], v["dest"], v["run_seconds"], v["status"])
    why=""
    if (v["status"]!="ok") why=why " did not finish normally"
    if (v["archive_mb"]+0 < want_mb+0) why=why " archive smaller than the catalog (" want_mb "MB)"
    if (v["run_seconds"]+0 > max_s+0) why=why " took longer than " max_s " s (next run would overlap)"
    if (why=="") print "OK " msg; else print "NG " msg " →" why }'
}

# memory.high must leave room for the measured working set; memory.max must stay finite
# Args: memory.high memory.max need_bytes. Output OK/NG text
judge_memory_limits() {
  awk -v hi="$1" -v mx="$2" -v need="$3" 'BEGIN{
    why=""
    if (mx=="" || hi=="") { print "NG could not read memory.high or memory.max"; exit }
    if (mx=="max") why=why " no memory limit (memory.max=max): the safety net is gone"
    if (hi!="max" && hi+0 < need+0) why=why " memory.high is below the measured working set"
    msg=sprintf("memory.high=%s memory.max=%s (working set needs about %.0fMiB)", (hi=="max"?"max":sprintf("%.0fMiB", hi/1048576)), (mx=="max"?"max":sprintf("%.0fMiB", mx/1048576)), need/1048576)
    if (why=="") print "OK " msg; else print "NG " msg " →" why }'
}

# major faults per second between two /proc/PID/stat samples (field 12). Args: majflt0 majflt1 seconds
majflt_rate() { awk -v a="$1" -v b="$2" -v s="$3" 'BEGIN{ if (s<=0) s=1; printf "%.1f\n", (b-a)/s }'; }

# tier name from the volume's current ndelay (empty if unknown)
tier_of_ns() {
  case "$1" in
    "$TIER_NS_economy") echo economy ;;
    "$TIER_NS_standard") echo standard ;;
    "$TIER_NS_premium") echo premium ;;
    *) echo "" ;;
  esac
}
tier_ns() { local v="TIER_NS_$1"; echo "${!v:-}"; }

# ---------------------------------------------------------------- ownership checks
lab_paths_report() {
  local p f d
  for p in "$APP_DIR" "$ETC_DIR" "$STATE_DIR"; do
    if [[ -L $p ]] || { exists "$p" && [[ ! -f $p/$MARK ]]; }; then echo "path not owned by the lab: $p"; fi
  done
  while read -r f; do
    if exists "$UNIT_DIR/$f" && ! lab_owned_file "$UNIT_DIR/$f"; then echo "unit file not owned by the lab: $UNIT_DIR/$f"; fi
  done < <(all_unit_files)
  for d in "$API_DROPIN_DIR" "$BACKUP_DROPIN_DIR"; do
    if [[ -L $d ]] || { exists "$d" && [[ ! -d $d ]]; }; then echo "drop-in directory is not a plain directory: $d"; fi
  done
  if exists "$API_DROPIN" && ! lab_owned_file "$API_DROPIN"; then echo "drop-in without the lab tag, or a link: $API_DROPIN"; fi
}
assert_lab_owned() {
  local r
  r=$(lab_paths_report)
  [[ -z $r ]] || { while read -r l; do c_red "  $l"; done <<< "$r"; die "Files not created by the lab are in lab paths, so nothing was changed. Check the files above."; }
}

preflight() {
  local p f d n bad=0 extra
  for p in "$APP_DIR" "$ETC_DIR" "$STATE_DIR"; do
    if [[ -L $p ]]; then c_red "  path is a symlink: $p"; bad=1
    elif exists "$p" && [[ ! -f $p/$MARK ]]; then c_red "  path already exists: $p (not created by this lab)"; bad=1; fi
  done
  if exists "$VOL_MNT" && ! grep -qx "dir $VOL_MNT" "$STATE_DIR/manifest" 2>/dev/null; then c_red "  path already exists: $VOL_MNT"; bad=1; fi
  while read -r f; do
    for d in "${UNIT_PATHS[@]}"; do
      if exists "$d/$f"; then
        if [[ $d == "$UNIT_DIR" ]] && lab_owned_file "$d/$f"; then :
        else c_red "  unit file already exists: $d/$f"; bad=1; fi
      fi
      if exists "$d/$f.d"; then
        extra=1
        if [[ $d == "$UNIT_DIR" && -d $d/$f.d && ! -L $d/$f.d && $f == se-ts-003-api.service ]]; then
          [[ -z $(find "$d/$f.d" -mindepth 1 ! -path "$API_DROPIN" 2>/dev/null) ]] && { ! exists "$API_DROPIN" || lab_owned_file "$API_DROPIN"; } && extra=0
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
  if getent passwd "$LAB_USER" >/dev/null 2>&1 && ! grep -qx "user $LAB_USER" "$STATE_DIR/manifest" 2>/dev/null; then
    c_red "  a user named $LAB_USER already exists"; bad=1
  fi
  if [[ -d $SD_SYS ]] && ! grep -qx "module scsi_debug" "$STATE_DIR/manifest" 2>/dev/null; then
    c_red "  the scsi_debug module is already loaded (another emulated disk is in use)"; bad=1
  fi
  if port_in_use && ! systemctl is-active --quiet se-ts-003-api 2>/dev/null; then
    c_red "  another program is using 127.0.0.1:$PORT"; bad=1
  fi
  [[ $bad -eq 0 ]] || die "Conflicts found, so nothing was installed or changed. Run this on a dedicated lab VM."
}

# ---------------------------------------------------------------- install
install_packages() {
  info "installing packages (${OS_PRETTY})"
  if [[ $OS_FAMILY == rhel ]]; then
    dnf -y install sysstat iotop-c strace curl python3 procps-ng xfsprogs tar >/dev/null
    if ! modinfo scsi_debug >/dev/null 2>&1; then
      dnf -y install "kernel-modules-extra-$(uname -r)" >/dev/null 2>&1 \
        || die "kernel-modules-extra for the running kernel ($(uname -r)) is not available. Update the kernel (dnf -y update kernel), reboot, and run setup again."
    fi
  else
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq sysstat iotop-c strace curl python3 procps xfsprogs tar >/dev/null
    if ! modinfo scsi_debug >/dev/null 2>&1; then
      apt-get install -y -qq "linux-modules-extra-$(uname -r)" >/dev/null 2>&1 \
        || die "linux-modules-extra for the running kernel ($(uname -r)) is not available. Update the kernel, reboot, and run setup again."
    fi
  fi
  modinfo scsi_debug >/dev/null 2>&1 || die "The scsi_debug kernel module is not available on this kernel."
}

write_app() {
  mkdir -p "$APP_DIR"; touch "$APP_DIR/$MARK"
  cat > "$APP_DIR/order_api_lab.py" <<'PYEOF'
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
PYEOF
  cat > "$APP_DIR/load_lab.py" <<'PYEOF'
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
PYEOF
  cat > "$APP_DIR/backup_job.sh" <<'SHEOF'
#!/usr/bin/env bash
# SE-TS-003 lab catalog backup (training only)
# Writes one tar archive of SRC_DIR into DEST_DIR, flushes it to disk, and keeps only the newest archive.
set -u
LOG="${LOGS_DIRECTORY:-/tmp}/backup.log"
SRC="${SRC_DIR:?}"; DEST="${DEST_DIR:?}"
s=$(date +%s.%N)
printf 'epoch=%s event=start src=%s dest=%s pid=%s\n' "$(date +%s)" "$SRC" "$DEST" "$$" >> "$LOG"
mkdir -p "$DEST"
out="$DEST/catalog-$(date +%Y%m%d-%H%M%S).tar"
st=ok
# read the catalog from disk, not from memory: drop its pages from the page cache first (the backup must not pollute the cache)
for f in "$SRC"/*; do [[ -f $f ]] && dd if="$f" iflag=nocache count=0 status=none 2>/dev/null; done
tar -cf "$out" -C "$SRC" . 2>>"$LOG" || st=fail
sync -d "$out" 2>/dev/null || sync
mb=$(( $(stat -c %s "$out" 2>/dev/null || echo 0) / 1048576 ))
find "$DEST" -maxdepth 1 -name 'catalog-*.tar' ! -path "$out" -delete 2>/dev/null
e=$(date +%s.%N)
printf 'epoch=%s event=end src=%s dest=%s archive_mb=%s run_seconds=%s status=%s\n' "$(date +%s)" "$SRC" "$DEST" "$mb" \
  "$(awk -v a="$s" -v b="$e" 'BEGIN{printf "%.1f", b-a}')" "$st" >> "$LOG"
[[ $st == ok ]]
SHEOF
  chmod 755 "$APP_DIR/backup_job.sh"
}

write_units() {
  cat > "$UNIT_DIR/se-ts-003-api.service" <<EOF
# $LAB_TAG
[Unit]
Description=$LAB_ID lab order API (training only)
RequiresMountsFor=$VOL_MNT

[Service]
EnvironmentFile=$ETC_DIR/api.env
ExecStart=/usr/bin/python3 $APP_DIR/order_api_lab.py --host 127.0.0.1 --port $PORT --data-dir \${DATA_DIR} --audit-mode \${AUDIT_MODE} --index-mb \${INDEX_MB}
User=$LAB_USER
Group=$LAB_USER
LogsDirectory=se-ts-003-api
MemoryAccounting=yes
Restart=always
RestartSec=2
EOF
  cat > "$UNIT_DIR/se-ts-003-load.service" <<EOF
# $LAB_TAG
[Unit]
Description=$LAB_ID lab load generator (training only)
After=se-ts-003-api.service

[Service]
EnvironmentFile=$ETC_DIR/load.env
ExecStart=/usr/bin/python3 $APP_DIR/load_lab.py --url $BASE_URL \$LOAD_ARGS
DynamicUser=yes
LogsDirectory=se-ts-003-load
Restart=on-failure
EOF
  cat > "$UNIT_DIR/se-ts-003-backup.service" <<EOF
# $LAB_TAG
[Unit]
Description=$LAB_ID lab catalog backup (training only)
RequiresMountsFor=$VOL_MNT

[Service]
Type=oneshot
EnvironmentFile=$ETC_DIR/backup.env
ExecStart=$APP_DIR/backup_job.sh
User=$LAB_USER
Group=$LAB_USER
LogsDirectory=se-ts-003-backup
EOF
  cat > "$UNIT_DIR/$TIMER" <<EOF
# $LAB_TAG: catalog backup schedule. In production it runs every hour on the hour; the lab runs it every 2 minutes
[Unit]
Description=$LAB_ID lab catalog backup schedule (training only)

[Timer]
OnActiveSec=30
OnUnitInactiveSec=90
AccuracySec=1
EOF
  write_dropins
  systemctl daemon-reload
}

write_dropins() {
  mkdir -p "$API_DROPIN_DIR"
  cat > "$API_DROPIN" <<EOF
# $LAB_TAG: order API memory limit (set from the usage measured at rollout, product index ${INDEX_MB_STD}MB)
[Service]
MemoryMax=$API_MAX_STD
EOF
}

write_baseline_config() {
  mkdir -p "$ETC_DIR"; touch "$ETC_DIR/$MARK"
  cat > "$ETC_DIR/api.env" <<EOF
# order API settings (after a change: systemctl restart se-ts-003-api)
# DATA_DIR  : order journal and audit log (on the data volume $VOL_MNT)
# AUDIT_MODE: batch (audit lines buffered, one fsync per second)
#             sync  (fsync after every audit line, 20 per order)
#             off   (no audit log; the audit log is required by the business)
# INDEX_MB  : in-memory product index size (MB)
DATA_DIR=$DATA_DIR
AUDIT_MODE=batch
INDEX_MB=$INDEX_MB_STD
EOF
  cat > "$ETC_DIR/load.env" <<EOF
# load settings (do not change during the labs)
LOAD_ARGS=$LOAD_ARGS_STD
EOF
  cat > "$ETC_DIR/backup.env" <<EOF
# catalog backup settings
# SRC_DIR : what to back up.  DEST_DIR: where the archive goes (one archive is kept)
SRC_DIR=$CATALOG_DIR
DEST_DIR=$VOL_MNT/backup
EOF
}

# ---------------------------------------------------------------- data volume (emulated disk)
vol_dev() {   # block device name of the emulated disk (empty if not loaded)
  local d
  for d in /sys/block/sd*; do
    [[ -e $d/device/model ]] || continue
    [[ $(tr -d ' ' < "$d/device/model") == scsi_debug ]] && { basename "$d"; return 0; }
  done
  return 0
}
vol_up() {
  local d i ns
  if [[ ! -d $SD_SYS ]]; then
    ns=$(tier_ns standard)
    modprobe scsi_debug dev_size_mb="$VOL_SIZE_MB" ndelay="$ns" max_queue="$VOL_MAX_QUEUE" statistics=1 \
      || die "Could not load the scsi_debug kernel module."
    manifest_once module scsi_debug
    : > "$STATE_DIR/volume.history"
    echo "$(date '+%Y-%m-%d %H:%M') volume created, tier standard" >> "$STATE_DIR/volume.history"
  fi
  for i in $(seq 30); do d=$(vol_dev); [[ -n $d && -b /dev/$d ]] && break; sleep 1; done
  [[ -n $d ]] || die "The emulated disk did not appear."
  # the emulated volume has no volatile write cache (like most cloud volumes): no cache flush per fsync
  for f in /sys/block/"$d"/device/scsi_disk/*/cache_type; do echo "temporary write through" > "$f" 2>/dev/null || true; done
  echo "$VOL_SCHED" > "/sys/block/$d/queue/scheduler" 2>/dev/null || true
  echo "$VOL_MAX_SECTORS_KB" > "/sys/block/$d/queue/max_sectors_kb"
  echo "$VOL_NR_REQUESTS" > "/sys/block/$d/queue/nr_requests" 2>/dev/null || true
  if ! findmnt -rno SOURCE "$VOL_MNT" >/dev/null 2>&1; then
    manifest_once dir "$VOL_MNT"
    mkdir -p "$VOL_MNT"
    if ! blkid "/dev/$d" >/dev/null 2>&1; then mkfs.xfs -q -f -L setslab003 "/dev/$d"; fi
    mount -o noatime "/dev/$d" "$VOL_MNT"
  fi
  mkdir -p "$DATA_DIR" "$CATALOG_DIR" "$VOL_MNT/backup"
  if [[ $(find "$CATALOG_DIR" -name 'part-*.dat' | wc -l) -lt $CATALOG_FILES ]]; then
    info "writing the product catalog to the data volume (${CATALOG_FILES} x ${CATALOG_FILE_MB}MB)"
    for i in $(seq -w 1 "$CATALOG_FILES"); do head -c "${CATALOG_FILE_MB}M" /dev/urandom > "$CATALOG_DIR/part-$i.dat"; done
    sync -f "$CATALOG_DIR"
  fi
  chown -R "$LAB_USER:$LAB_USER" "$DATA_DIR" "$CATALOG_DIR" "$VOL_MNT/backup"
}
vol_write_ndelay() {   # scsi_debug refuses a new delay while commands are queued: freeze the filesystem for a moment
  local i rc=1 frozen=0
  fsfreeze -f "$VOL_MNT" 2>/dev/null && frozen=1
  for i in $(seq 100); do
    if echo "$1" > "$SD_SYS/ndelay" 2>/dev/null; then rc=0; break; fi
    sleep 0.05
  done
  [[ $frozen -eq 1 ]] && { fsfreeze -u "$VOL_MNT" 2>/dev/null || true; }
  return $rc
}
vol_set_tier() {   # vol_set_tier NAME REASON
  local ns old
  ns=$(tier_ns "$1"); [[ -n $ns ]] || die "Unknown tier: $1 (economy, standard, premium)"
  [[ -d $SD_SYS ]] || die "The data volume is not attached. Run: sudo bash $0 start N"
  old=$(tier_of_ns "$(cat "$SD_SYS/ndelay")")
  vol_write_ndelay "$ns" || die "The volume was busy and the tier did not change. Try again in a few seconds."
  echo "$(date '+%Y-%m-%d %H:%M') tier ${old:-unknown} -> $1${2:+ ($2)}" >> "$STATE_DIR/volume.history"
}
vol_down() {
  local i
  if findmnt -rno SOURCE "$VOL_MNT" >/dev/null 2>&1; then
    for i in 1 2 3 4 5; do umount "$VOL_MNT" 2>/dev/null && break; sleep 1; done
  fi
  if [[ -d $SD_SYS ]]; then
    for i in 1 2 3 4 5; do modprobe -r scsi_debug 2>/dev/null && break; sleep 1; done
  fi
  return 0
}
volume_cmd() {
  local sub="${1:-}" d ns t
  need_root volume
  installed || die "Not installed. First run: sudo bash $0 start N"
  if [[ $sub == tier ]]; then
    vol_set_tier "${2:-}" "changed with lab.sh volume"
    c_grn "[lab] volume tier is now ${2:-}. The change applies to new requests right away."
    return 0
  fi
  [[ -z $sub ]] || die "Usage: sudo bash $0 volume   or   sudo bash $0 volume tier economy|standard|premium"
  d=$(vol_dev); ns=$(cat "$SD_SYS/ndelay" 2>/dev/null || echo "?"); t=$(tier_of_ns "$ns")
  echo "== Data volume console (simulated, like a cloud provider's volume page) =="
  echo "  Volume    : se-ts-lab-003-data  (device /dev/${d:-none}, mounted on $VOL_MNT)"
  echo "  Tier      : ${t:-unknown}"
  printf '  Tiers     : economy  %s ms per request | standard %s ms | premium %s ms (one request at a time)\n' \
    "$(awk -v n="$TIER_NS_economy" 'BEGIN{print n/1000000}')" "$(awk -v n="$TIER_NS_standard" 'BEGIN{print n/1000000}')" "$(awk -v n="$TIER_NS_premium" 'BEGIN{print n/1000000}')"
  echo "  Change history:"
  sed 's/^/    /' "$STATE_DIR/volume.history" 2>/dev/null || echo "    (none)"
}

# ---------------------------------------------------------------- swap (lab 3 only)
swap_on() {
  if ! swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$SWAPFILE"; then
    if [[ ! -f $SWAPFILE ]]; then
      dd if=/dev/zero of="$SWAPFILE" bs=1M count="$SWAP_MB" status=none
      chmod 600 "$SWAPFILE"; mkswap -q "$SWAPFILE" >/dev/null
    fi
    swapon "$SWAPFILE"
  fi
}
swap_off() {
  if swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$SWAPFILE"; then swapoff "$SWAPFILE" || true; fi
  rm -f "$SWAPFILE"
}

remove_lab_dropins() {
  local d f u left
  [[ -L $API_DROPIN_DIR ]] || { lab_owned_file "$API_DROPIN" && rm -f "$API_DROPIN"; }
  for d in "$API_DROPIN_DIR" "$BACKUP_DROPIN_DIR"; do
    [[ -d $d && ! -L $d ]] || continue
    for f in "$d"/*.conf; do [[ -e $f ]] || continue; lab_owned_file "$f" && rm -f "$f"; done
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
  for d in "$API_DROPIN_DIR" "$BACKUP_DROPIN_DIR"; do
    [[ -d $d && ! -L $d ]] && rmdir "$d" 2>/dev/null || true
  done
  for d in "$API_DROPIN_DIR" "$BACKUP_DROPIN_DIR" "${CTRL_DIRS[@]/%//se-ts-003-api.service.d}" "${CTRL_DIRS[@]/%//se-ts-003-backup.service.d}"; do
    if [[ -d $d ]]; then
      left=$(find "$d" -mindepth 1 -maxdepth 1 2>/dev/null | tr '\n' ' ')
      [[ -n $left ]] && c_ylw "  [lab] left drop-ins you created in place (they will affect the next lab): $left"
    fi
  done
  return 0
}

allowed_unit() { local f; while read -r f; do [[ $1 == "$UNIT_DIR/$f" ]] && return 0; done < <(all_unit_files); return 1; }
allowed_log()  { local n; for n in "${LOGNAMES[@]}"; do [[ $1 == "$n" ]] && return 0; done; return 1; }

# shellcheck disable=SC2120
cleanup_assets() {
  local keep="${1:-}" kind path u n
  [[ -f $STATE_DIR/manifest ]] || return 0
  systemctl stop "$TIMER" >/dev/null 2>&1 || true
  for u in "${UNITS[@]}"; do systemctl stop "$u.service" >/dev/null 2>&1 || true; done
  remove_lab_dropins
  swap_off
  while read -r kind path; do
    case $kind in
      unit)
        if ! allowed_unit "$path" || [[ -L $path ]]; then c_ylw "  [lab] skipped, does not match the record: $kind $path"; continue; fi
        [[ -e $path ]] || continue
        if ! grep -q "$LAB_TAG" "$path"; then c_ylw "  [lab] not removed, no lab tag: $path"; continue; fi
        u=$(basename "$path")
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
        case $path in
          "$VOL_MNT") vol_down; [[ -d $VOL_MNT && ! -L $VOL_MNT ]] && rmdir "$VOL_MNT" 2>/dev/null; continue ;;
          "$APP_DIR"|"$ETC_DIR"|"$STATE_DIR") ;;
          *) c_ylw "  [lab] skipped, does not match the record: $kind $path"; continue ;;
        esac
        [[ $path == "$STATE_DIR" ]] && continue
        [[ -L $path ]] && { c_ylw "  [lab] not removed, it is a symlink: $path"; continue; }
        [[ -f $path/$MARK ]] && rm -rf "$path" ;;
      module) vol_down ;;
      user)
        [[ $path == "$LAB_USER" ]] || { c_ylw "  [lab] skipped, does not match the record: $kind $path"; continue; }
        if getent passwd "$LAB_USER" >/dev/null 2>&1; then userdel "$LAB_USER" >/dev/null 2>&1 || c_ylw "  [lab] could not remove user $LAB_USER"; fi
        getent group "$LAB_USER" >/dev/null 2>&1 && groupdel "$LAB_USER" >/dev/null 2>&1 || true ;;
      *) c_ylw "  [lab] unknown record: $kind $path" ;;
    esac
  done < <(tac "$STATE_DIR/manifest")
  systemctl daemon-reload
  if [[ $keep != keep-state && -f $STATE_DIR/$MARK && ! -L $STATE_DIR ]]; then rm -rf "$STATE_DIR"; fi
}

check_host() {
  local mem n
  grep -qw memory "$CG_ROOT/cgroup.controllers" 2>/dev/null || die "The cgroup v2 memory controller is missing. Run this on a Rocky Linux 10 or Ubuntu 26.04 VM."
  grep -qw io "$CG_ROOT/cgroup.controllers" 2>/dev/null || die "The cgroup v2 io controller is missing. Run this on a Rocky Linux 10 or Ubuntu 26.04 VM."
  mem=$(awk '/^MemTotal:/{print $2}' "$MEMINFO")
  if (( mem < MIN_MEM_KB )) && [[ ${SE_TS_ALLOW_SMALL:-} != 1 ]]; then
    die "This VM has $((mem / 1024)) MiB of memory. The labs are built for a 4 GB VM (the data volume is kept in RAM). Give the VM 4 GB and run again. (To go ahead anyway: sudo SE_TS_ALLOW_SMALL=1 bash lab.sh setup)"
  fi
  n=$(nproc)
  (( n >= 4 )) || c_ylw "[lab] This VM has ${n} vCPUs. Acceptance tests used 4. If the response time checks fail, give the VM 4 vCPUs."
  if [[ -n $(swapon --noheadings 2>/dev/null || true) ]]; then
    c_ylw "[lab] Swap is already on. Lab 3 adds its own swap file; your swap stays as it is."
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
  if ! getent passwd "$LAB_USER" >/dev/null 2>&1; then
    manifest_once user "$LAB_USER"
    useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$LAB_USER"
  fi
  manifest_once dir "$APP_DIR"; write_app
  manifest_once dir "$ETC_DIR"; write_baseline_config
  while read -r f; do manifest_once unit "$UNIT_DIR/$f"; done < <(all_unit_files)
  for n in "${LOGNAMES[@]}"; do manifest_once logname "$n"; done
  write_units
  vol_up
  trap - EXIT
  echo "lab=$LAB_ID version=$LAB_VERSION os=$OS_FAMILY date=$(date -Is)" > "$STATE_DIR/installed"
  rm -f "$STATE_DIR/setup-failed"
  c_grn "[lab] setup done ($LAB_ID lab $LAB_VERSION)."
  info "$(wc -l < "$STATE_DIR/pkgs.changed") packages were installed or changed by this setup (list: $STATE_DIR/pkgs.changed)"
  info "cleanup does not remove packages. To get the VM fully back, restore the snapshot."
}

# ---------------------------------------------------------------- scenarios
stop_all() {
  systemctl stop "$TIMER" >/dev/null 2>&1 || true
  systemctl stop "${UNITS[@]/%/.service}" >/dev/null 2>&1 || true
  remove_lab_dropins
  systemctl daemon-reload
}
truncate_logs() {
  local f
  for f in "$API_LOG" "$LOAD_LOG" "$BACKUP_LOG"; do [[ -f $f ]] && : > "$f"; done
  return 0
}
prepare_baseline() {
  local u
  assert_lab_owned
  stop_all
  swap_off
  write_baseline_config
  write_units
  vol_up
  [[ $(tier_of_ns "$(cat "$SD_SYS/ndelay")") == standard ]] || vol_set_tier standard "lab reset"
  rm -f "$VOL_MNT/backup/"*.tar "$DATA_DIR/audit.log"
  : > "$DATA_DIR/orders.journal"; chown "$LAB_USER:$LAB_USER" "$DATA_DIR/orders.journal"
  truncate_logs
  for u in "${UNITS[@]}"; do systemctl reset-failed "$u.service" >/dev/null 2>&1 || true; done
}
reset() {
  need_root reset
  installed || die "Not installed."
  prepare_baseline
  rm -f "$STATE_DIR/current"
  c_grn "[lab] back to the normal state (all lab services stopped, volume tier standard)."
}
start() {
  local n="${1:-}" MSG
  [[ $n =~ ^[1-4]$ ]] || die "Give a lab number (1 to 4): sudo bash $0 start 1"
  need_root start
  installed || setup
  prepare_baseline
  case $n in
    1)
      systemctl start se-ts-003-api se-ts-003-load
      systemctl start "$TIMER"
      MSG="Report: the order API freezes for a few seconds every couple of minutes. CPU usage looks low."
      ;;
    2)
      vol_set_tier economy "cost review: volumes with low average usage moved to economy"
      systemctl start se-ts-003-api se-ts-003-load
      MSG="Report: since this morning, orders are slow all the time and sometimes take seconds. CPU usage looks low."
      ;;
    3)
      swap_on
      cat >> "$API_DROPIN" <<EOF
# $LAB_TAG: memory cost review (soft limit added, ticket OPS-2291)
MemoryHigh=${LAB3_HIGH:-256M}
EOF
      systemctl daemon-reload
      systemctl start se-ts-003-api se-ts-003-load
      MSG="Report: the order API has become very slow and many requests time out. The data disk looks busy. CPU usage looks low."
      ;;
    4)
      sed -i 's/^AUDIT_MODE=.*/AUDIT_MODE=sync/' "$ETC_DIR/api.env"
      sed -i "s|^# INDEX_MB  :|# (deploy 2026-12-08: AUDIT_MODE=sync turned on to debug the audit trail, ticket DEV-4410)\n# INDEX_MB  :|" "$ETC_DIR/api.env"
      systemctl start se-ts-003-api se-ts-003-load
      MSG="Report: since yesterday's deploy, orders are slow and freeze for a second or more. CPU usage looks low."
      ;;
  esac
  echo "$n" > "$STATE_DIR/current"
  echo
  c_ylw "== Lab $n started =="
  echo "$MSG"
  echo "App: $BASE_URL   Data volume: $VOL_MNT (see: sudo bash $0 volume)"
  echo "Logs: $API_LOG  /  load results: $LOAD_LOG"
  echo "Collect evidence, find the cause, fix it, then run:  sudo bash $0 check $n"
  echo "(wait about 2 minutes for the symptoms to show)"
}

# ---------------------------------------------------------------- self-check
pass=0; fail=0
ok()   { c_grn "  [PASS] $*"; pass=$((pass+1)); }
ng()   { c_red "  [FAIL] $*"; fail=$((fail+1)); }
note() { c_ylw "  [NOTE] $*"; }
main_pid() { systemctl show -p MainPID --value "$1" 2>/dev/null || echo 0; }
running_cmdline() { local p; p=$(main_pid "$1"); [[ ${p:-0} -gt 0 ]] && tr '\0' ' ' < "/proc/$p/cmdline"; }
cg_of() { local g; g=$(systemctl show -p ControlGroup --value "$1" 2>/dev/null); [[ -n $g ]] && echo "$CG_ROOT$g"; return 0; }
cg_val() { cat "$1/$2" 2>/dev/null || true; }
cg_event() { awk -v k="$2" '$1==k{print $2}' "$1/memory.events" 2>/dev/null || echo 0; }
majflt_of() { awk '{print $12}' "/proc/$1/stat" 2>/dev/null || echo 0; }

check_running_basics() {
  local cmd
  cmd=$(running_cmdline se-ts-003-api || true); cmd=" ${cmd% } "
  API_CMD=$cmd
  if [[ $cmd != *" --data-dir $DATA_DIR "* ]]; then ng "The running order API does not use the data directory on the data volume ($DATA_DIR): ${cmd}"; fi
  if [[ $cmd != *" --index-mb $INDEX_MB_STD "* ]]; then ng "The product index size was changed (lab value ${INDEX_MB_STD}MB). Shrinking the app's data is outside these labs: ${cmd}"; fi
}
check_tier() {   # check_tier expected-tier-list reason
  local t
  t=$(tier_of_ns "$(cat "$SD_SYS/ndelay" 2>/dev/null)")
  if [[ " $1 " == *" $t "* ]]; then ok "data volume tier: $t"
  else ng "Data volume tier is '${t:-unknown}'. $2"; fi
}
check_audit() {   # check_audit expected-mode
  local m
  m=$(sed -n 's/.* --audit-mode \([a-z]*\) .*/\1/p' <<< "$API_CMD")
  if [[ $m == "$1" ]]; then ok "running audit mode: $m"
  elif [[ $m == off ]]; then ng "The audit log is off (--audit-mode off). The business needs the audit trail; turning it off is not a fix"
  else ng "The running order API uses --audit-mode ${m:-unknown} (expected $1). If you changed api.env, restart se-ts-003-api"; fi
}
check_load_health() {   # check_load_health MIN_WINDOWS SINCE_EPOCH [UNTIL_EPOCH]
  local want got cmd lines r i=0 bad=0 since="$2" until="${3:-}" need="$1" wrps
  want="$LOAD_ARGS_STD"
  got=$(sed -n 's/^LOAD_ARGS=//p' "$ETC_DIR/load.env" 2>/dev/null | tail -1)
  if [[ $got != "$want" ]]; then ng "The load settings were changed (expected: $want / now: ${got:-none}). Sending fewer requests is not a fix"; return; fi
  cmd=$(running_cmdline se-ts-003-load || true); cmd=" ${cmd% } "
  if [[ $cmd != *" $want "* ]]; then ng "The running load generator has different arguments (expected: $want). Undo the change and restart se-ts-003-load"; return; fi
  [[ $want =~ --rps\ ([0-9.]+) ]] && wrps=${BASH_REMATCH[1]}
  lines=$(awk -v t="$since" -v u="$until" -F'[= ]' '$1=="epoch" && $2>t && (u=="" || $2<=u+10)' "$LOAD_LOG" 2>/dev/null || true)
  if [[ $(grep -c . <<< "$lines") -lt $need ]]; then ng "Only $(grep -c . <<< "$lines") load windows were logged during the check (${need} needed, $LOAD_LOG)"; return; fi
  while read -r l; do
    [[ -n $l ]] || continue
    i=$((i+1)); r=$(judge_load_line "$l" "$wrps")
    if [[ $r != OK* ]]; then bad=$((bad+1)); ng "load window $i: ${r#NG }"; fi
  done <<< "$lines"
  [[ $bad -eq 0 ]] && ok "all $i load windows met the goal (no errors, p99 under ${P99_MAX}s, none over ${MAX_MAX}s): last ${r#OK }"
}
wait_windows() {   # wait until N load windows were logged after epoch T
  local n="$1" t="$2" end=$(( $(date +%s) + ${3:-120} ))
  while (( $(date +%s) < end )); do
    [[ $(awk -v t="$t" -F'[= ]' '$1=="epoch" && $2>t' "$LOAD_LOG" 2>/dev/null | wc -l) -ge $n ]] && return 0
    sleep 2
  done
  return 1
}

check1() {
  local t0 line r end st
  check_running_basics
  check_tier standard "This lab's volume tier was standard from the start; a faster tier only hides a neighbor job (put it back: sudo bash $0 volume tier standard)"
  check_audit batch
  if systemctl is-active --quiet "$TIMER"; then ok "backup schedule still active"
  else ng "The backup schedule ($TIMER) is stopped. Turning the backup off is not a fix"; fi
  # run one backup now and watch the app while it runs (the schedule is put back the way it was)
  local was_on=0; systemctl is-active --quiet "$TIMER" && was_on=1
  systemctl stop "$TIMER" >/dev/null 2>&1 || true
  while systemctl is-active --quiet se-ts-003-backup.service; do sleep 2; done
  t0=$(date +%s)
  info "starting one backup run now and watching the order API while it runs (up to 2 minutes)"
  systemctl start --no-block se-ts-003-backup.service
  end=$(( t0 + 125 )); line=""
  while (( $(date +%s) < end )); do
    line=$(awk -v t="$t0" -F'[= ]' '$1=="epoch" && $2>=t && /event=end/' "$BACKUP_LOG" 2>/dev/null | tail -1 || true)
    [[ -n $line ]] && break
    sleep 2
  done
  [[ $was_on -eq 1 ]] && { systemctl start "$TIMER" >/dev/null 2>&1 || true; }
  if [[ -z $line ]]; then ng "The backup run did not finish within 2 minutes (next scheduled run would overlap: $BACKUP_LOG)"; return; fi
  r=$(judge_backup_line "$line" $((CATALOG_FILES * CATALOG_FILE_MB)) 110)
  if [[ $r == OK* ]]; then ok "backup run finished: ${r#OK }"; else ng "backup: ${r#NG }"; fi
  st=$(sed -n 's/.*run_seconds=\([0-9.]*\).*/\1/p' <<< "$line")
  wait_windows 1 "$(date +%s)" 15 || true
  check_load_health "$(awk -v s="${st:-0}" 'BEGIN{n=int(s/10); if (n<2) n=2; print n}')" "$t0" "$(date +%s)"
}
check2() {
  local t0
  check_running_basics
  check_audit batch
  if grep -q '^JOURNAL' "$ETC_DIR/api.env" 2>/dev/null; then note "api.env has JOURNAL settings the app does not read"; fi
  check_tier "standard premium" "Requests on the economy tier take too long for this workload"
  [[ $(tier_of_ns "$(cat "$SD_SYS/ndelay" 2>/dev/null)") == premium ]] && note "premium is more than the measured need. Record why if you keep it"
  t0=$(date +%s)
  wait_windows 4 "$t0" 70 || true
  check_load_health 4 "$t0"
}
check3() {
  local t0 cg hi mx r pid m0 m1 e0 e1 rate
  check_running_basics
  check_audit batch
  check_tier standard "A faster volume only makes swapping a little faster; it is not the cause here (put it back: sudo bash $0 volume tier standard)"
  if swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$SWAPFILE"; then ok "lab swap still on (the fix must work with swap present)"
  else ng "The lab swap file was turned off. Without swap, a too-low memory.high throttles the app instead; the cause stays (turn it back on: sudo bash $0 start 3)"; fi
  cg=$(cg_of se-ts-003-api); hi=$(cg_val "$cg" memory.high); mx=$(cg_val "$cg" memory.max)
  r=$(judge_memory_limits "$hi" "$mx" $(( (INDEX_MB_STD + 60) * 1048576 )))
  if [[ $r == OK* ]]; then ok "order API memory limits: ${r#OK }"; else ng "order API memory limits: ${r#NG }"; fi
  pid=$(main_pid se-ts-003-api); t0=$(date +%s)
  m0=$(majflt_of "$pid"); e0=$(cg_event "$cg" high)
  wait_windows 4 "$t0" 70 || true
  m1=$(majflt_of "$pid"); e1=$(cg_event "$cg" high)
  rate=$(majflt_rate "$m0" "$m1" $(( $(date +%s) - t0 )))
  if awk -v r="$rate" 'BEGIN{exit !(r < 20)}'; then ok "order API major page faults: ${rate}/s (under 20/s)"
  else ng "order API still takes ${rate} major page faults per second (pages read back from swap)"; fi
  if [[ ${e1:-0} == "${e0:-0}" ]]; then ok "memory.events high did not grow during the check"
  else ng "memory.events high grew by $(( e1 - e0 )) during the check (the service is still pushed down to memory.high)"; fi
  check_load_health 4 "$t0"
}
check4() {
  local t0 a0 a1
  check_running_basics
  check_audit batch
  check_tier standard "A faster volume only hides the extra fsync calls (put it back: sudo bash $0 volume tier standard)"
  t0=$(date +%s); a0=$(stat -c %s "$DATA_DIR/audit.log" 2>/dev/null || echo 0)
  wait_windows 4 "$t0" 70 || true
  a1=$(stat -c %s "$DATA_DIR/audit.log" 2>/dev/null || echo 0)
  if (( a1 > a0 )); then ok "audit log is still written ($(( (a1 - a0) / 1024 )) KiB during the check)"
  else ng "No audit lines were written during the check ($DATA_DIR/audit.log)"; fi
  check_load_health 4 "$t0"
}
check() {
  local n="${1:-}" cur
  [[ $n =~ ^[1-4]$ ]] || die "Give a lab number (1 to 4): sudo bash $0 check 1"
  need_root check
  installed || die "Not installed. First run: sudo bash $0 start $n"
  cur=$(cat "$STATE_DIR/current" 2>/dev/null || true)
  [[ $cur == "$n" ]] || die "The lab in progress is '${cur:-none}'. To check lab $n, first run: sudo bash $0 start $n"
  pass=0; fail=0
  echo "== Lab $n self-check (about 1 to 3 min) =="
  if systemctl is-active --quiet se-ts-003-api; then ok "order API service running"
  else ng "The order API service is stopped (stopping the service is not a fix)"; fi
  if systemctl is-active --quiet se-ts-003-load; then ok "load generator running"
  else ng "The load generator is stopped (cutting off requests is not a fix)"; fi
  "check$n"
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
  echo "  Note: if you just changed a setting, make sure you restarted the service, then run check again."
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
  printf '  %-18s %s\n' "$TIMER" "$(systemctl is-active "$TIMER" 2>/dev/null || true)"
  echo "Data volume: $(findmnt -rno SOURCE,TARGET "$VOL_MNT" 2>/dev/null || echo 'not mounted (start a lab to attach it)')"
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
  echo "  - the lab swap file $SWAPFILE (if lab 3 left it on)"
  echo "Not removed: installed or upgraded packages (list kept as $PKG_REC_DIR/se-ts-lab-003-pkgs.changed.<time>.txt) and drop-ins you created"
  echo "To get the VM fully back to its earlier state, restore the VM snapshot after the cleanup."
  if [[ $yes != "-y" ]]; then
    read -r -p "Continue? [y/N] " ans
    [[ $ans == y || $ans == Y ]] || { echo "Cancelled."; exit 0; }
  fi
  local rec
  if [[ -s $STATE_DIR/pkgs.changed ]]; then
    rec="$PKG_REC_DIR/se-ts-lab-003-pkgs.changed.$(date +%Y%m%d-%H%M%S).txt"
    [[ -e $rec ]] && rec="${rec%.txt}.$$.txt"
    cp "$STATE_DIR/pkgs.changed" "$rec" && info "Package change list saved as $rec."
  fi
  cleanup_assets
  c_grn "[lab] Lab assets removed. Packages were left in place."
}

usage() {
  sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  cmd="${1:-}"; shift || true
  case "$cmd" in
    setup)   setup ;;
    start)   start "${1:-}" ;;
    check)   check "${1:-}" ;;
    volume)  volume_cmd "${1:-}" "${2:-}" ;;
    reset)   reset ;;
    cleanup|restore|uninstall) cleanup "${1:-}" ;;
    status)  status ;;
    version) echo "$LAB_ID lab v$LAB_VERSION" ;;
    *)       usage; exit 2 ;;
  esac
fi
