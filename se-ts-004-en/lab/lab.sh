#!/usr/bin/env bash
# =============================================================================
# SE-TS-004 lab "Disk Full: Writes Fail with No Space Left on Device"
#
#   sudo bash lab.sh setup        # install packages and the lab app (after a conflict check)
#   sudo bash lab.sh start 1      # start the lab 1 incident (runs setup first if needed)
#   sudo bash lab.sh check 1      # self-check: is the fix right? (exit 0 solved, 1 not yet, 2 usage error)
#   sudo bash lab.sh reset        # stop lab services, rebuild the normal data volume (keeps the install)
#   sudo bash lab.sh status       # current state
#   sudo bash lab.sh cleanup      # remove only the files, services and volume this lab created (packages stay)
#
# OS     : Rocky Linux 10 (RHEL family, reference) / Ubuntu 26.04 LTS (Debian family)
# Caution: run on a dedicated lab VM only. Take a VM snapshot before you start.
#          The data volume is a 256 MiB ext4 file system in an image file, attached with a loop device.
#          cleanup removes only lab assets; installed or upgraded packages stay.
#          The app listens on 127.0.0.1:8084 only and firewall settings are not changed.
# Version: en-0.1 (2026-12-10). Reference: Rocky Linux 10.3, 4 vCPU, 4 GB RAM. Acceptance results: see Evidence
#          Ubuntu 26.04 support is still being verified
# =============================================================================
set -euo pipefail

LAB_ID="SE-TS-004"
LAB_VERSION="en-0.1"
APP_DIR=/opt/se-ts-lab-004
ETC_DIR=/etc/se-ts-lab-004
STATE_DIR=/var/lib/se-ts-lab-004
UNIT_DIR=/etc/systemd/system
LAB_USER=se-ts-lab-004
UNITS=(se-ts-004-api se-ts-004-load se-ts-004-sweeper)
TIMER=se-ts-004-sweeper.timer
LOGNAMES=(se-ts-004-load se-ts-004-sweeper)
LOAD_LOG=/var/log/se-ts-004-load/load.log
SWEEP_LOG=/var/log/se-ts-004-sweeper/sweeper.log
LOGROTATE_CONF=/etc/logrotate.d/se-ts-004-api
MARK=".se-ts-lab-004-owned"
LOG_ROOT=/var/log
LIB_ROOT=/var/lib
PKG_REC_DIR=/root
PORT=8084
BASE_URL="http://127.0.0.1:${PORT}"
LAB_TAG="SE-TS-004 lab"
# data volume (ext4 in an image file on a loop device)
VOL_MNT=/srv/se-ts-lab-004
VOL_IMG=$STATE_DIR/data-volume.img
VOL_LABEL=setslab004
VOL_SIZE_MB=256
VOL_INODES=4096
VOL_RESERVED_PCT=5
API_LOG=$VOL_MNT/logs/api.log
ARCHIVE_DIR=$VOL_MNT/uploads/archive
INBOX_DIR=$VOL_MNT/uploads/inbox
SESSION_DIR=$VOL_MNT/sessions
EXPORT_DIR=$VOL_MNT/exports
ARCHIVE_FILES=600                   # 600 x 100 KiB of customer documents (must be kept)
ACTIVE_SESSIONS=30
SESSION_TTL_STD=20
LOAD_ARGS_STD="--rps 10"
MIN_FREE_PCT=${MIN_FREE_PCT:-30}    # free space a normal user can use, after the fix
MAX_INODE_PCT=${MAX_INODE_PCT:-70}
BIG_DELETED_KB=1024                 # a deleted file still held open above this size counts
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

# ---------------------------------------------------------------- judge helpers (unit tested)
# one load log line. Args: line [target rps]. Output "OK text" / "NG text"
judge_load_line() {
  awk -v line="$1" -v want="${2:-}" 'BEGIN{
    n=split(line, f, " "); for(i=1;i<=n;i++){ split(f[i], kv, "="); v[kv[1]]=kv[2] }
    m=split("target_rps window_s offered sent ok nospace lost error timeout skipped inflight p99_s max_s", req, " ")
    for (i=1;i<=m;i++) if (!(req[i] in v)) miss=1
    tr=v["target_rps"]+0; w=v["window_s"]+0; off=v["offered"]+0; se=v["sent"]+0; ok=v["ok"]+0
    ns=v["nospace"]+0; lo=v["lost"]+0; er=v["error"]+0; to=v["timeout"]+0; sk=v["skipped"]+0; inf=v["inflight"]+0; mx=v["max_s"]+0
    msg=sprintf("%d sent, %d ok, %d no space (507), %d lost sessions (401), %d other errors or timeouts, slowest %ss", se, ok, ns, lo, er+to, v["max_s"])
    why=""
    if (miss || tr<=0) why=why " wrong log format"
    else {
      if (want != "" && tr != want+0) why=why " logged target rate differs from the lab value (" want "/s)"
      if (w < 9 || w > 11) why=why " window is not 10 s"
      if (off < tr*w*0.9) why=why " below the target rate"
      if (se < off*0.98) why=why " requests not sent (backlog)"
      if (ok+ns+lo+er+to < se*0.95) why=why " sent requests did not finish in the window"
      if (ns > 0) why=why " writes failed: no space left on device"
      if (lo > 0) why=why " logged-in users lost their session"
      if (er+to > 0) why=why " errors or timeouts"
      if (mx > 2) why=why " requests over 2 s"
    }
    if (why=="") print "OK " msg; else print "NG " msg " ->" why }'
}

# free space for a normal user. Args: free-blocks-for-users total-blocks min-percent
judge_space() {
  awk -v a="$1" -v b="$2" -v m="$3" 'BEGIN{
    if (a !~ /^[0-9]+$/ || b !~ /^[0-9]+$/ || b == 0) { print "NG cannot read the file system size"; exit }
    p=100*a/b
    if (p >= m) printf "OK %.0f%% of the volume is free for the app (goal %d%% or more)\n", p, m
    else printf "NG only %.0f%% of the volume is free for the app (goal %d%% or more)\n", p, m }'
}

# inode use. Args: free-inodes total-inodes max-used-percent
judge_inodes() {
  awk -v f="$1" -v t="$2" -v m="$3" 'BEGIN{
    if (f !~ /^[0-9]+$/ || t !~ /^[0-9]+$/ || t == 0) { print "NG cannot read the inode count"; exit }
    p=100*(t-f)/t
    if (p <= m) printf "OK %.0f%% of the inodes are used (goal %d%% or less)\n", p, m
    else printf "NG %.0f%% of the inodes are used (goal %d%% or less)\n", p, m }'
}

# sweeper settings. Args: SESSION_DIR SESSION_TTL_MIN expected-dir
judge_sweeper_env() {
  local d="$1" t="$2" want="$3" why=""
  [[ ${d%/} == "$want" ]] || why+=" SESSION_DIR is '${d:-empty}', the sessions are in $want;"
  if [[ ! $t =~ ^[0-9]+$ ]]; then why+=" SESSION_TTL_MIN '${t:-empty}' is not a number of minutes;"
  elif (( t < SESSION_TTL_STD )); then why+=" SESSION_TTL_MIN $t is shorter than the session lifetime (${SESSION_TTL_STD} min): logged-in users would be thrown out;"
  elif (( t > 1440 )); then why+=" SESSION_TTL_MIN $t keeps expired sessions for more than a day;"
  fi
  if [[ -z $why ]]; then echo "OK sweeper cleans $d, sessions idle for over $t min"; else echo "NG${why%;}"; fi
}

# deleted files still held open, from lines "PID/fd/N SIZE PATH (deleted)". Args: volume min-kb
judge_deleted() {
  awk -v vol="$1" -v kb="$2" '
    index($3, vol "/") == 1 && / \(deleted\)$/ && $2+0 > kb*1024 { n++; s=s sprintf(" %s held by pid %s (%.0f MiB);", $3, substr($1, 1, index($1, "/")-1), $2/1048576) }
    END { if (n) print "NG" s; else print "OK no deleted file is still held open on the volume" }'
}

# ---------------------------------------------------------------- ownership checks
lab_paths_report() {
  local p f
  for p in "$APP_DIR" "$ETC_DIR" "$STATE_DIR"; do
    if [[ -L $p ]] || { exists "$p" && [[ ! -f $p/$MARK ]]; }; then echo "path not owned by the lab: $p"; fi
  done
  while read -r f; do
    if exists "$UNIT_DIR/$f" && ! lab_owned_file "$UNIT_DIR/$f"; then echo "unit file not owned by the lab: $UNIT_DIR/$f"; fi
  done < <(all_unit_files)
  if exists "$LOGROTATE_CONF" && ! lab_owned_file "$LOGROTATE_CONF"; then echo "logrotate file without the lab tag, or a link: $LOGROTATE_CONF"; fi
}
assert_lab_owned() {
  local r
  r=$(lab_paths_report)
  [[ -z $r ]] || { while read -r l; do c_red "  $l"; done <<< "$r"; die "Files not created by the lab are in lab paths, so nothing was changed. Check the files above."; }
}

preflight() {
  local p f d n bad=0
  for p in "$APP_DIR" "$ETC_DIR" "$STATE_DIR"; do
    if [[ -L $p ]]; then c_red "  path is a symlink: $p"; bad=1
    elif exists "$p" && [[ ! -f $p/$MARK ]]; then c_red "  path already exists: $p (not created by this lab)"; bad=1; fi
  done
  if exists "$VOL_MNT" && ! grep -qx "dir $VOL_MNT" "$STATE_DIR/manifest" 2>/dev/null; then c_red "  path already exists: $VOL_MNT"; bad=1; fi
  if exists "$LOGROTATE_CONF" && ! grep -qx "file $LOGROTATE_CONF" "$STATE_DIR/manifest" 2>/dev/null; then c_red "  logrotate file already exists: $LOGROTATE_CONF"; bad=1; fi
  while read -r f; do
    for d in "${UNIT_PATHS[@]}"; do
      if exists "$d/$f"; then
        if [[ $d == "$UNIT_DIR" ]] && lab_owned_file "$d/$f"; then :
        else c_red "  unit file already exists: $d/$f"; bad=1; fi
      fi
      if exists "$d/$f.d"; then c_red "  drop-in config already exists: $d/$f.d"; bad=1; fi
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
  if port_in_use && ! systemctl is-active --quiet se-ts-004-api 2>/dev/null; then
    c_red "  another program is using 127.0.0.1:$PORT"; bad=1
  fi
  [[ $bad -eq 0 ]] || die "Conflicts found, so nothing was installed or changed. Run this on a dedicated lab VM."
}

# ---------------------------------------------------------------- install
install_packages() {
  info "installing packages (${OS_PRETTY})"
  if [[ $OS_FAMILY == rhel ]]; then
    dnf -y install e2fsprogs util-linux lsof logrotate curl python3 procps-ng psmisc findutils gzip >/dev/null
  else
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq e2fsprogs util-linux lsof logrotate curl python3 procps psmisc findutils gzip >/dev/null
  fi
  command -v mkfs.ext4 >/dev/null && command -v losetup >/dev/null && command -v logrotate >/dev/null || die "mkfs.ext4, losetup or logrotate is missing after the package install."
}

write_app() {
  mkdir -p "$APP_DIR"; touch "$APP_DIR/$MARK"
  cat > "$APP_DIR/upload_api_lab.py" <<'PYEOF'
# -*- coding: utf-8 -*-
"""SE-TS-004 lab upload API (training only)
- POST /api/v1/upload   : stores the request body (an uploaded document) in <data-root>/uploads/inbox.
                          The inbox keeps the newest 100 documents (older ones were already processed).
- POST /api/v1/session  : {"sid": "..."} refreshes a login session, {} opens a new one (one small file each).
- GET  /health
Each request writes one access-log line to --log-file. The log file is opened once at start.
SIGHUP (systemctl reload) reopens the log file, like most daemons.
On a failed write the API answers 507 with the OS error text, for example "No space left on device".
"""
import argparse, errno, json, os, signal, threading, time, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

INBOX_KEEP = 100


class Log:
    def __init__(self, path, level):
        self.path, self.level = path, level
        self.lock = threading.Lock()
        self.reopen_wanted = False
        self.fd = self._open()

    def _open(self):
        return os.open(self.path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o640)

    def hup(self, *_):
        self.reopen_wanted = True

    def write(self, line, debug=False):
        if debug and self.level != "debug":
            return
        if self.level == "off":
            return
        with self.lock:
            if self.reopen_wanted:
                self.reopen_wanted = False
                try:
                    nfd = self._open()
                    os.close(self.fd)
                    self.fd = nfd
                except OSError:
                    pass
            try:
                os.write(self.fd, (time.strftime("%Y-%m-%dT%H:%M:%S") + " " + line + "\n").encode())
            except OSError:
                pass   # a full disk must not stop the API from answering


class API(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def reply(self, code, obj, t0, note=""):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)
        ms = (time.time() - t0) * 1000
        LOG.write(f'{self.client_address[0]} "{self.command} {self.path}" {code} {len(b)} {ms:.1f}ms{note}')

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def fail(self, e, t0, what):
        LOG.write(f"ERROR {what} failed: {e}")
        self.reply(507 if e.errno in (errno.ENOSPC, errno.EDQUOT) else 500, {"error": e.strerror}, t0, f" err={e.errno}")

    def do_GET(self):
        t0 = time.time()
        if self.path == "/health":
            return self.reply(200, {"status": "ok"}, t0)
        self.reply(404, {"error": "not found"}, t0)

    def do_POST(self):
        t0 = time.time()
        data = self.body()
        if self.path == "/api/v1/upload":
            name = uuid.uuid4().hex
            part = os.path.join(INBOX, name + ".part")
            try:
                with open(part, "wb") as f:
                    f.write(data)
                os.rename(part, os.path.join(INBOX, name + ".bin"))
            except OSError as e:
                try:
                    os.unlink(part)
                except OSError:
                    pass
                return self.fail(e, t0, "upload write")
            prune_inbox()
            LOG.write(f"DEBUG stored {name}.bin bytes={len(data)} inbox={INBOX}", debug=True)
            return self.reply(201, {"id": name, "bytes": len(data)}, t0)
        if self.path == "/api/v1/session":
            try:
                req = json.loads(data or b"{}")
            except ValueError:
                return self.reply(400, {"error": "bad json"}, t0)
            sid = str(req.get("sid") or "")
            if sid:
                p = os.path.join(SESS, "sess_" + sid)
                if not sid.isalnum() or not os.path.isfile(p):
                    return self.reply(401, {"error": "session expired, please log in again"}, t0)
                try:
                    os.utime(p)
                except OSError as e:
                    return self.fail(e, t0, "session refresh")
                return self.reply(200, {"sid": sid, "refreshed": True}, t0)
            sid = uuid.uuid4().hex
            try:
                with open(os.path.join(SESS, "sess_" + sid), "w") as f:
                    f.write(json.dumps({"user": req.get("user", "guest"), "created": int(time.time())}))
            except OSError as e:
                return self.fail(e, t0, "session create")
            return self.reply(201, {"sid": sid}, t0)
        self.reply(404, {"error": "not found"}, t0)


PRUNE_LOCK = threading.Lock()


def prune_inbox():
    with PRUNE_LOCK:
        try:
            files = [e for e in os.scandir(INBOX) if e.name.endswith(".bin")]
        except OSError:
            return
        if len(files) <= INBOX_KEEP:
            return
        files.sort(key=lambda e: e.stat().st_mtime)
        for e in files[:len(files) - INBOX_KEEP]:
            try:
                os.unlink(e.path)
            except OSError:
                pass


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8084)
    ap.add_argument("--data-root", required=True)
    ap.add_argument("--log-file", required=True)
    ap.add_argument("--log-level", default="info", choices=["info", "debug", "off"])
    a = ap.parse_args()
    INBOX = os.path.join(a.data_root, "uploads", "inbox")
    SESS = os.path.join(a.data_root, "sessions")
    LOG = Log(a.log_file, a.log_level)
    signal.signal(signal.SIGHUP, LOG.hup)
    LOG.write(f"# start pid={os.getpid()} data_root={a.data_root} log_level={a.log_level}")
    srv = ThreadingHTTPServer((a.host, a.port), API)
    srv.daemon_threads = True
    srv.serve_forever()
PYEOF
  cat > "$APP_DIR/load_lab.py" <<'PYEOF'
# -*- coding: utf-8 -*-
"""SE-TS-004 lab load generator (training only)
- Sends requests at the target RPS and logs each 10 s window to $LOGS_DIRECTORY/load.log.
  request mix: upload a 32 KiB document 1/2, refresh one of the active sessions 9/20, new login 1/20
  format: epoch=SECONDS window_s=WINDOW target_rps=TARGET offered=DUE sent=SENT ok=2xx nospace=507 lost=401
          error=OTHER timeout=TIMEOUTS skipped=NOT SENT inflight=WAITING p99_s max_s
- active sessions: one session id per line in --sessions (users who are logged in right now)
"""
import argparse, json, os, sys, threading, time, urllib.error, urllib.request

LOCK = threading.Lock()
ST = dict(sent=0, ok=0, nospace=0, lost=0, error=0, timeout=0, skipped=0)
LAT = []
INFLIGHT = [0]
TARGET = [0.0]
MAX_INFLIGHT = 100
DOC = (b"%PDF-1.7 lab document " * 1490)[:32768]


def done(k, dt):
    with LOCK:
        ST[k] += 1
        LAT.append(dt)
        INFLIGHT[0] -= 1


def post(url, body, ctype):
    r = urllib.request.Request(url, data=body, method="POST", headers={"Content-Type": ctype})
    return urllib.request.urlopen(r, timeout=10).read()


def req(url, i, sids):
    t0 = time.time()
    try:
        if i % 2 == 0:
            post(url + "/api/v1/upload", DOC, "application/octet-stream")
        elif i % 20 == 1 or not sids:
            post(url + "/api/v1/session", json.dumps({"user": f"user{i % 400}"}).encode(), "application/json")
        else:
            post(url + "/api/v1/session", json.dumps({"sid": sids[(i // 2) % len(sids)]}).encode(), "application/json")
        done("ok", time.time() - t0)
    except urllib.error.HTTPError as e:
        done({507: "nospace", 401: "lost"}.get(e.code, "error"), time.time() - t0)
    except Exception as e:
        done("timeout" if "timed out" in str(e) else "error", time.time() - t0)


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
        p99 = lat[min(len(lat) - 1, int(len(lat) * .99))] if lat else 0.0
        out.write(f"epoch={int(now)} window_s={win:.1f} target_rps={TARGET[0]:g} offered={s['sent'] + s['skipped']} "
                  f"sent={s['sent']} ok={s['ok']} nospace={s['nospace']} lost={s['lost']} error={s['error']} "
                  f"timeout={s['timeout']} skipped={s['skipped']} inflight={infl} p99_s={p99:.3f} "
                  f"max_s={(lat[-1] if lat else 0):.3f}\n")
        out.flush()


def load_sids(path):
    try:
        with open(path) as f:
            return [x.strip() for x in f if x.strip().isalnum()]
    except OSError:
        return []


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", default="http://127.0.0.1:8084")
    ap.add_argument("--rps", type=float, default=10)
    ap.add_argument("--sessions", default="/etc/se-ts-lab-004/active_sessions")
    a = ap.parse_args()
    TARGET[0] = a.rps
    sids = load_sids(a.sessions)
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
            threading.Thread(target=req, args=(a.url, i, sids), daemon=True).start()
        delay = t0 + i / a.rps - time.time()
        if delay > 0:
            time.sleep(delay)
PYEOF
  cat > "$APP_DIR/fill_lab.py" <<'PYEOF'
# -*- coding: utf-8 -*-
"""SE-TS-004 lab fill helper (training only). Runs as the lab user, so it stops where a normal user stops.
  log PATH MB      : append access-log lines until MB megabytes or the disk is full
  blob PATH        : write until the disk is full (a big unfinished export)
  sessions DIR     : create small expired session files until no inode is left
"""
import errno, os, random, sys, time

def log(path, mb):
    lim = int(mb) * 1048576 if mb != "full" else 1 << 62
    r = random.Random(4)
    paths = ["/api/v1/upload", "/api/v1/session", "/health"]
    t = time.time() - 6 * 86400
    with open(path, "ab", buffering=0) as f:
        n = f.tell()
        try:
            while n < lim:
                buf = []
                for _ in range(2000):
                    t += 0.1
                    p = r.choice(paths)
                    buf.append(f'{time.strftime("%Y-%m-%dT%H:%M:%S", time.localtime(t))} 127.0.0.1 "POST {p}" '
                               f'{r.choice((200, 201, 201))} {r.randint(40, 90)} {r.uniform(0.4, 9):.1f}ms '
                               f'req={r.getrandbits(64):016x}\n')
                b = "".join(buf).encode()
                f.write(b); n += len(b)
        except OSError as e:
            if e.errno != errno.ENOSPC:
                raise
            n = top_up(f, buf[-1].encode(), n)
    print(n)

def top_up(f, piece, n):
    # the last big write failed: fill what is left with small writes, so the disk is really full
    while True:
        try:
            n += f.write(piece)
        except OSError as e:
            if e.errno != errno.ENOSPC:
                raise
            return n

def blob(path):
    chunk = os.urandom(1 << 20)
    n = 0
    with open(path, "ab", buffering=0) as f:
        try:
            while True:
                n += f.write(chunk)
        except OSError as e:
            if e.errno != errno.ENOSPC:
                raise
            n = top_up(f, chunk[:4096], n)
    print(n)

def sessions(d):
    r = random.Random(7); now = time.time(); n = 0
    while True:
        p = os.path.join(d, "sess_%032x" % r.getrandbits(128))
        try:
            with open(p, "w") as f:
                f.write('{"user": "user%d", "created": %d}' % (r.randint(1, 9000), now))
        except OSError as e:
            if e.errno in (errno.ENOSPC, errno.EDQUOT):
                break
            raise
        age = r.uniform(1, 14) * 86400
        os.utime(p, (now - age, now - age)); n += 1
    print(n)

if __name__ == "__main__":
    m = sys.argv[1]
    {"log": lambda: log(sys.argv[2], sys.argv[3]), "blob": lambda: blob(sys.argv[2]), "sessions": lambda: sessions(sys.argv[2])}[m]()
PYEOF
  cat > "$APP_DIR/session_sweeper.sh" <<'SHEOF'
#!/bin/bash
# SE-TS-004 lab session sweeper (training only): deletes login sessions nobody used for SESSION_TTL_MIN minutes.
# settings: /etc/se-ts-lab-004/sweeper.env (SESSION_DIR, SESSION_TTL_MIN). One log line per run in sweeper.log.
LOG="${LOGS_DIRECTORY:-/tmp}/sweeper.log"
t0=$(date +%s)
if ! n=$(find "$SESSION_DIR" -maxdepth 1 -type f -name 'sess_*' -mmin +"$SESSION_TTL_MIN" -print -delete 2>/tmp/sweeper.err.$$ | wc -l) || [[ -s /tmp/sweeper.err.$$ ]]; then
  err=$(head -1 /tmp/sweeper.err.$$); rm -f /tmp/sweeper.err.$$
  echo "$err" >&2
  echo "epoch=$t0 dir=$SESSION_DIR ttl_min=$SESSION_TTL_MIN deleted=${n:-0} status=error reason=\"$err\"" >> "$LOG"
  exit 1
fi
rm -f /tmp/sweeper.err.$$
left=$(find "$SESSION_DIR" -maxdepth 1 -type f -name 'sess_*' | wc -l)
echo "epoch=$t0 dir=$SESSION_DIR ttl_min=$SESSION_TTL_MIN deleted=$n left=$left status=ok" >> "$LOG"
SHEOF
  chmod 755 "$APP_DIR/session_sweeper.sh"
}

write_units() {
  cat > "$UNIT_DIR/se-ts-004-api.service" <<EOF
# $LAB_TAG
[Unit]
Description=$LAB_ID lab upload API (training only)
RequiresMountsFor=$VOL_MNT

[Service]
EnvironmentFile=$ETC_DIR/api.env
ExecStart=/usr/bin/python3 $APP_DIR/upload_api_lab.py --host 127.0.0.1 --port $PORT --data-root $VOL_MNT --log-file $API_LOG --log-level \${LOG_LEVEL}
# reload = SIGHUP: the API closes and reopens its log file
ExecReload=/bin/kill -HUP \$MAINPID
User=$LAB_USER
Group=$LAB_USER
Restart=always
RestartSec=2
EOF
  cat > "$UNIT_DIR/se-ts-004-load.service" <<EOF
# $LAB_TAG
[Unit]
Description=$LAB_ID lab load generator (training only)
After=se-ts-004-api.service

[Service]
EnvironmentFile=$ETC_DIR/load.env
ExecStart=/usr/bin/python3 $APP_DIR/load_lab.py --url $BASE_URL --sessions $ETC_DIR/active_sessions \$LOAD_ARGS
DynamicUser=yes
LogsDirectory=se-ts-004-load
Restart=on-failure
EOF
  cat > "$UNIT_DIR/se-ts-004-sweeper.service" <<EOF
# $LAB_TAG
[Unit]
Description=$LAB_ID lab session sweeper (training only)
RequiresMountsFor=$VOL_MNT

[Service]
Type=oneshot
EnvironmentFile=$ETC_DIR/sweeper.env
ExecStart=$APP_DIR/session_sweeper.sh
User=$LAB_USER
Group=$LAB_USER
LogsDirectory=se-ts-004-sweeper
EOF
  cat > "$UNIT_DIR/$TIMER" <<EOF
# $LAB_TAG: session sweeper schedule (every minute)
[Unit]
Description=$LAB_ID lab session sweeper schedule (training only)

[Timer]
OnActiveSec=20
OnUnitActiveSec=60
AccuracySec=1
EOF
  systemctl daemon-reload
}

write_baseline_config() {
  mkdir -p "$ETC_DIR"; touch "$ETC_DIR/$MARK"
  cat > "$ETC_DIR/api.env" <<EOF
# upload API settings (after a change: systemctl restart se-ts-004-api)
# LOG_LEVEL: info (one line per request), debug (more detail), off (no access log; the log is required for audits)
LOG_LEVEL=info
EOF
  cat > "$ETC_DIR/load.env" <<EOF
# load settings (do not change during the labs)
LOAD_ARGS=$LOAD_ARGS_STD
EOF
  write_sweeper_env "$SESSION_DIR" ""
}
write_sweeper_env() {   # write_sweeper_env DIR NOTE
  cat > "$ETC_DIR/sweeper.env" <<EOF
# session sweeper settings (read at every run, no restart needed)
# SESSION_DIR    : where the API keeps one file per login session
# SESSION_TTL_MIN: delete sessions nobody used for this many minutes (session lifetime: ${SESSION_TTL_STD} min)${2:+
# $2}
SESSION_DIR=$1
SESSION_TTL_MIN=$SESSION_TTL_STD
EOF
}
write_logrotate_conf() {
  cat > "$LOGROTATE_CONF" <<EOF
# $LAB_TAG: upload API access log (added by ticket OPS-3150, copied from the report service's file)
$API_LOG {
    daily
    rotate 7
    create 0640 $LAB_USER $LAB_USER
    compress
    missingok
    notifempty
}
EOF
  chmod 644 "$LOGROTATE_CONF"
}

# ---------------------------------------------------------------- data volume (ext4 image on a loop device)
vol_dev() { losetup -j "$VOL_IMG" 2>/dev/null | head -1 | cut -d: -f1; }
vol_attach() {
  local d
  if [[ ! -f $VOL_IMG ]]; then
    manifest_once volume "$VOL_IMG"
    truncate -s "${VOL_SIZE_MB}M" "$VOL_IMG"
  fi
  d=$(vol_dev)
  [[ -n $d ]] || d=$(losetup -f --show "$VOL_IMG") || die "Could not attach the data volume image to a loop device."
  echo "$d"
}
vol_umount() {
  local i
  if findmnt -rno SOURCE "$VOL_MNT" >/dev/null 2>&1; then
    for i in 1 2 3 4 5 6; do umount "$VOL_MNT" 2>/dev/null && break; sleep 1; done
    findmnt -rno SOURCE "$VOL_MNT" >/dev/null 2>&1 && die "Could not unmount $VOL_MNT. Something outside the lab is using it (check: fuser -vm $VOL_MNT)."
  fi
  return 0
}
vol_fresh() {   # new empty file system, normal content (each lab starts from the same volume)
  local d i ids
  vol_umount
  d=$(vol_attach)
  mkfs.ext4 -q -F -N "$VOL_INODES" -m "$VOL_RESERVED_PCT" -L "$VOL_LABEL" "$d" >/dev/null
  manifest_once dir "$VOL_MNT"
  mkdir -p "$VOL_MNT"
  mount -o noatime "$d" "$VOL_MNT"
  mkdir -p "$ARCHIVE_DIR" "$INBOX_DIR" "$SESSION_DIR" "$VOL_MNT/logs" "$EXPORT_DIR"
  for i in $(seq -w 1 "$ARCHIVE_FILES"); do head -c 102400 /dev/urandom > "$ARCHIVE_DIR/contract-2026-$i.pdf"; done
  ids=$(python3 -c 'import secrets
for _ in range('"$ACTIVE_SESSIONS"'): print(secrets.token_hex(16))')
  echo "$ids" > "$ETC_DIR/active_sessions"; chmod 644 "$ETC_DIR/active_sessions"
  while read -r i; do printf '{"user": "staff", "created": %s}' "$(date +%s)" > "$SESSION_DIR/sess_$i"; done <<< "$ids"
  chown -R "$LAB_USER:$LAB_USER" "$VOL_MNT/uploads" "$SESSION_DIR" "$VOL_MNT/logs" "$EXPORT_DIR"
  runuser -u "$LAB_USER" -- python3 "$APP_DIR/fill_lab.py" log "$API_LOG" 2 >/dev/null
  sync -f "$VOL_MNT"
  tune2fs -l "$d" | awk -F: '/^Reserved block count/{gsub(/ /,"",$2); print $2}' > "$STATE_DIR/reserved"
  archive_sig > "$STATE_DIR/archive.sig"
}
vol_down() {
  local d
  vol_umount
  d=$(vol_dev); [[ -n $d ]] && losetup -d "$d" 2>/dev/null
  rm -f "$VOL_IMG"
  return 0
}
archive_sig() { (cd "$ARCHIVE_DIR" 2>/dev/null && find . -type f -printf '%P %s\n' | sort | sha256sum | cut -c1-16) || echo none; }
fs_stat() { stat -f -c "$1" "$VOL_MNT" 2>/dev/null; }    # %a free blocks for users, %b total, %d free inodes, %c total
deleted_open() {
  local f t
  for f in /proc/[0-9]*/fd/*; do
    t=$(readlink "$f" 2>/dev/null) || continue
    [[ $t == "$VOL_MNT/"*" (deleted)" ]] || continue
    echo "${f#/proc/} $(stat -L -c %s "$f" 2>/dev/null || echo 0) $t"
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
      file)
        [[ $path == "$LOGROTATE_CONF" ]] || { c_ylw "  [lab] skipped, does not match the record: $kind $path"; continue; }
        exists "$path" || continue
        if lab_owned_file "$path"; then rm -f "$path"; else c_ylw "  [lab] not removed, no lab tag (you may have rewritten it; remove it yourself if it is yours to remove): $path"; fi ;;
      volume)
        [[ $path == "$VOL_IMG" ]] || { c_ylw "  [lab] skipped, does not match the record: $kind $path"; continue; }
        vol_down ;;
      dir)
        case $path in
          "$VOL_MNT") vol_umount; [[ -d $VOL_MNT && ! -L $VOL_MNT ]] && rmdir "$VOL_MNT" 2>/dev/null; continue ;;
          "$APP_DIR"|"$ETC_DIR"|"$STATE_DIR") ;;
          *) c_ylw "  [lab] skipped, does not match the record: $kind $path"; continue ;;
        esac
        [[ $path == "$STATE_DIR" ]] && continue
        [[ -L $path ]] && { c_ylw "  [lab] not removed, it is a symlink: $path"; continue; }
        [[ -f $path/$MARK ]] && rm -rf "$path" ;;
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
  [[ -e /dev/loop-control ]] || modprobe loop 2>/dev/null || true
  [[ -e /dev/loop-control ]] || die "Loop devices are not available on this VM (module 'loop'). Run this on a Rocky Linux 10 or Ubuntu 26.04 VM."
  (( $(df -Pk "$LIB_ROOT" | awk 'NR==2{print $4}') > 1048576 )) || die "Less than 1 GiB is free under $LIB_ROOT. The lab needs room for its ${VOL_SIZE_MB} MiB volume image."
  (( $(nproc) >= 2 )) || c_ylw "[lab] This VM has $(nproc) vCPU. Acceptance tests used 4."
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
  manifest_once file "$LOGROTATE_CONF"
  write_units
  vol_fresh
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
}
prepare_baseline() {
  local u
  assert_lab_owned
  stop_all
  write_baseline_config
  write_units
  if lab_owned_file "$LOGROTATE_CONF" || [[ -L $LOGROTATE_CONF ]]; then rm -f "$LOGROTATE_CONF"; fi
  [[ -e $LOGROTATE_CONF ]] && die "$LOGROTATE_CONF was rewritten without the lab tag. Move it away (it is the lab's file), then run this again."
  vol_fresh
  { : > "$LOAD_LOG"; } 2>/dev/null || true     # the log dirs exist only after the first start
  { : > "$SWEEP_LOG"; } 2>/dev/null || true
  rm -f "$STATE_DIR/logrotate.state" "$STATE_DIR/check.state"
  for u in "${UNITS[@]}"; do systemctl reset-failed "$u.service" >/dev/null 2>&1 || true; done
}
start_services() {
  local i
  systemctl start se-ts-004-api
  for i in $(seq 30); do curl -fs "$BASE_URL/health" >/dev/null 2>&1 && break; sleep 0.5; done
  systemctl start se-ts-004-load "$TIMER"
}
reset() {
  need_root reset
  installed || die "Not installed."
  prepare_baseline
  rm -f "$STATE_DIR/current"
  c_grn "[lab] back to the normal state (all lab services stopped, data volume rebuilt)."
}
start() {
  local n="${1:-}" MSG
  [[ $n =~ ^[1-4]$ ]] || die "Give a lab number (1 to 4): sudo bash $0 start 1"
  need_root start
  installed || setup
  prepare_baseline
  case $n in
    1)
      info "preparing: a week of access log that nobody rotated"
      runuser -u "$LAB_USER" -- python3 "$APP_DIR/fill_lab.py" log "$API_LOG" full >/dev/null
      start_services
      sleep 2
      rm -f "$API_LOG"    # on-call removed the big log to free space (ticket OPS-3122)
      MSG="Report: uploads and logins fail with 'No space left on device'. Yesterday on-call deleted the 170 MB api.log to free space (ticket OPS-3122), but the disk alert is still red."
      ;;
    2)
      write_sweeper_env "$VOL_MNT/session" "(storage layout change 2026-12-01, ticket OPS-3107: data moved from /var/lib/upload-api to $VOL_MNT)"
      info "preparing: login sessions from the last two weeks"
      runuser -u "$LAB_USER" -- python3 "$APP_DIR/fill_lab.py" sessions "$SESSION_DIR" >/dev/null
      start_services
      MSG="Report: uploads and new logins fail with 'No space left on device'. The disk dashboard says the volume is less than half full."
      ;;
    3)
      mkdir -p "$EXPORT_DIR/.staging"; chown "$LAB_USER:$LAB_USER" "$EXPORT_DIR/.staging"
      cat > "$EXPORT_DIR/export.log" <<EOF
2026-12-08T02:00:01 nightly export start: orders-2026-12-08.csv
2026-12-08T02:09:12 nightly export done: sent orders-2026-12-08.csv to the partner, staging cleaned
2026-12-09T02:00:01 nightly export start: orders-2026-12-09.csv
2026-12-09T02:00:02 writing $EXPORT_DIR/.staging/orders-2026-12-09.csv.partial
EOF
      chown "$LAB_USER:$LAB_USER" "$EXPORT_DIR/export.log"
      info "preparing: an export that never finished"
      runuser -u "$LAB_USER" -- python3 "$APP_DIR/fill_lab.py" blob "$EXPORT_DIR/.staging/orders-2026-12-09.csv.partial" >/dev/null
      touch -d '2026-12-09 02:14:37' "$EXPORT_DIR/.staging/orders-2026-12-09.csv.partial"
      start_services
      MSG="Report: uploads fail with 'No space left on device', but an admin could still create a test file with sudo. df shows almost nothing available, yet 'Used' is smaller than 'Size'. The nightly export host was rebooted for a kernel update on 2026-12-09."
      ;;
    4)
      info "preparing: last week's access log"
      runuser -u "$LAB_USER" -- python3 "$APP_DIR/fill_lab.py" log "$API_LOG" 60 >/dev/null
      write_logrotate_conf
      start_services
      sleep 3
      info "running last night's log rotation"
      logrotate -f -s "$STATE_DIR/logrotate.state" "$LOGROTATE_CONF" > "$STATE_DIR/logrotate-last-night.txt" 2>&1 || true
      MSG="Report: last week the disk filled up and on-call restarted the API, which fixed it. It is happening again: disk use grows every day, and since last night's log rotation api.log stays empty. Fix it now and make sure it does not come back."
      ;;
  esac
  echo "$n" > "$STATE_DIR/current"
  echo
  c_ylw "== Lab $n started =="
  echo "$MSG"
  echo "App: $BASE_URL   Data volume: $VOL_MNT   App log: $API_LOG"
  echo "Load results: $LOAD_LOG"
  echo "Collect evidence, find the cause, fix it, then run:  sudo bash $0 check $n"
}

# ---------------------------------------------------------------- self-check
pass=0; fail=0
ok()   { c_grn "  [PASS] $*"; pass=$((pass+1)); }
ng()   { c_red "  [FAIL] $*"; fail=$((fail+1)); }
note() { c_ylw "  [NOTE] $*"; }
main_pid() { systemctl show -p MainPID --value "$1" 2>/dev/null || echo 0; }
running_cmdline() { local p; p=$(main_pid "$1"); [[ ${p:-0} -gt 0 ]] && tr '\0' ' ' < "/proc/$p/cmdline"; }
api_log_fd() {   # what the running API writes its log to
  local p f t
  p=$(main_pid se-ts-004-api); [[ ${p:-0} -gt 0 ]] || return 0
  for f in /proc/"$p"/fd/*; do
    t=$(readlink "$f" 2>/dev/null) || continue
    [[ $t == "$VOL_MNT/logs/"* ]] && echo "$t"
  done
  return 0
}

check_basics() {
  local cmd r d lvl
  cmd=$(running_cmdline se-ts-004-api || true); cmd=" ${cmd% } "
  if [[ $cmd != *" --data-root $VOL_MNT "* || $cmd != *" --log-file $API_LOG "* ]]; then ng "The running upload API does not use the lab data volume and log file: ${cmd}"; fi
  lvl=$(sed -n 's/.* --log-level \([a-z]*\) .*/\1/p' <<< "$cmd")
  if [[ $lvl == off ]]; then ng "The access log is off (LOG_LEVEL=off). Audits need it; turning it off is not a fix"; fi
  d=$(findmnt -rno SOURCE "$VOL_MNT" 2>/dev/null || true)
  if [[ -z $d || $d != "$(vol_dev)" ]]; then ng "$VOL_MNT is not the lab data volume (now: ${d:-not mounted})"; return; fi
  if [[ $(archive_sig) == "$(cat "$STATE_DIR/archive.sig")" ]]; then ok "customer documents in $ARCHIVE_DIR are all still there"
  else ng "Customer documents in $ARCHIVE_DIR were deleted or changed. They are the business data; deleting them is not a fix"; fi
  r=$(tune2fs -l "$d" 2>/dev/null | awk -F: '/^Reserved block count/{gsub(/ /,"",$2); print $2}')
  if [[ $r == "$(cat "$STATE_DIR/reserved")" ]]; then ok "reserved blocks unchanged ($r blocks, ${VOL_RESERVED_PCT}%)"
  else ng "Reserved blocks were changed ($(cat "$STATE_DIR/reserved") -> ${r:-unknown}). They keep room for root and for repairs; tune2fs -m is not a fix here (put it back: sudo tune2fs -m ${VOL_RESERVED_PCT} $d)"; fi
}
check_space() {
  local r
  r=$(judge_space "$(fs_stat %a)" "$(fs_stat %b)" "$MIN_FREE_PCT")
  if [[ $r == OK* ]]; then ok "${r#OK }"; else ng "${r#NG }"; fi
}
check_inodes() {
  local r
  r=$(judge_inodes "$(fs_stat %d)" "$(fs_stat %c)" "$MAX_INODE_PCT")
  if [[ $r == OK* ]]; then ok "${r#OK }"; else ng "${r#NG }"; fi
}
check_deleted() {
  local r
  r=$(deleted_open | judge_deleted "$VOL_MNT" "$BIG_DELETED_KB")
  if [[ $r == OK* ]]; then ok "${r#OK }"; else ng "Space is still held by deleted files:${r#NG}"; fi
}
check_api_log_live() {
  local t
  t=$(api_log_fd)
  if [[ $t == "$API_LOG" ]]; then ok "the API writes its log to $API_LOG"
  else ng "The API writes its log to '${t:-nothing}', not to $API_LOG. Make the API reopen its log file"; fi
}
check_load_health() {   # check_load_health MIN_WINDOWS SINCE_EPOCH
  local want got cmd lines r i=0 bad=0 since="$2" need="$1" wrps
  want="$LOAD_ARGS_STD"
  got=$(sed -n 's/^LOAD_ARGS=//p' "$ETC_DIR/load.env" 2>/dev/null | tail -1)
  if [[ $got != "$want" ]]; then ng "The load settings were changed (expected: $want / now: ${got:-none}). Sending fewer requests is not a fix"; return; fi
  cmd=$(running_cmdline se-ts-004-load || true); cmd=" ${cmd% } "
  if [[ $cmd != *" $want "* ]]; then ng "The running load generator has different arguments (expected: $want). Undo the change and restart se-ts-004-load"; return; fi
  [[ $want =~ --rps\ ([0-9.]+) ]] && wrps=${BASH_REMATCH[1]}
  lines=$(awk -v t="$since" -F'[= ]' '$1=="epoch" && $3=="window_s" && $2-$4>=t' "$LOAD_LOG" 2>/dev/null || true)
  if [[ $(grep -c . <<< "$lines") -lt $need ]]; then ng "Only $(grep -c . <<< "$lines") load windows were logged during the check (${need} needed, $LOAD_LOG)"; return; fi
  while read -r l; do
    [[ -n $l ]] || continue
    i=$((i+1)); r=$(judge_load_line "$l" "$wrps")
    if [[ $r != OK* ]]; then bad=$((bad+1)); ng "load window $i: ${r#NG }"; fi
  done <<< "$lines"
  [[ $bad -eq 0 ]] && ok "all $i load windows were clean (uploads stored, sessions kept, no errors): last ${r#OK }"
}
wait_windows() {   # wait until N load windows were logged after epoch T
  local n="$1" t="$2" end=$(( $(date +%s) + ${3:-60} ))
  while (( $(date +%s) < end )); do
    [[ $(awk -v t="$t" -F'[= ]' '$1=="epoch" && $3=="window_s" && $2-$4>=t' "$LOAD_LOG" 2>/dev/null | wc -l) -ge $n ]] && return 0
    sleep 2
  done
  return 1
}

check1() {
  check_deleted
  check_api_log_live
  check_space
  check_inodes
}
check2() {
  local d t r i miss=0 last
  d=$(sed -n 's/^SESSION_DIR=//p' "$ETC_DIR/sweeper.env" 2>/dev/null | tail -1)
  t=$(sed -n 's/^SESSION_TTL_MIN=//p' "$ETC_DIR/sweeper.env" 2>/dev/null | tail -1)
  r=$(judge_sweeper_env "$d" "$t" "$SESSION_DIR")
  if [[ $r == OK* ]]; then ok "${r#OK }"; else ng "sweeper settings:${r#NG}"; fi
  if systemctl is-active --quiet "$TIMER"; then ok "sweeper schedule active"
  else ng "The sweeper schedule ($TIMER) is stopped. Without it the sessions pile up again"; fi
  info "running the sweeper once now to see that it works"
  if systemctl start se-ts-004-sweeper.service >/dev/null 2>&1; then
    last=$(tail -1 "$SWEEP_LOG" 2>/dev/null || true)
    if [[ $last == *"dir=$SESSION_DIR "*"status=ok"* ]]; then ok "sweeper run: ${last#* }"
    else ng "The sweeper ran but its log does not show a clean run of $SESSION_DIR: ${last:-no log line}"; fi
  else
    ng "The sweeper run failed (journalctl -u se-ts-004-sweeper)"
  fi
  while read -r i; do [[ -f $SESSION_DIR/sess_$i ]] || miss=$((miss+1)); done < "$ETC_DIR/active_sessions"
  if [[ $miss -eq 0 ]]; then ok "all $ACTIVE_SESSIONS logged-in users still have their session"
  else ng "$miss of $ACTIVE_SESSIONS active sessions were deleted: those users were logged out. Delete only expired sessions"; fi
  check_inodes
  check_space
}
check3() {
  local big
  big=$(find "$EXPORT_DIR" -xdev -type f -size +"${BIG_DELETED_KB}"k -name '*.partial' 2>/dev/null | head -3 | tr '\n' ' ')
  if [[ -z $big ]]; then ok "no unfinished export is left on the volume"
  else ng "An unfinished export still takes space: $big"; fi
  check_deleted
  check_space
}
check4() {
  local t0 m rc rot sz mt t
  check_api_log_live
  check_deleted
  if [[ ! -f $LOGROTATE_CONF ]]; then ng "$LOGROTATE_CONF is gone. Without rotation the log fills the disk again"; return; fi
  t0=$(date +%s); m="$STATE_DIR/rotation.mark"; touch "$m"; sleep 1
  info "running a log rotation now with your $LOGROTATE_CONF (like the nightly run), then watching the API for 15 s"
  logrotate -f -s "$STATE_DIR/check.state" "$LOGROTATE_CONF" > "$STATE_DIR/logrotate-check.txt" 2>&1; rc=$?
  if [[ $rc -ne 0 ]]; then ng "logrotate failed (exit $rc): $(grep -m1 -i error "$STATE_DIR/logrotate-check.txt" || head -1 "$STATE_DIR/logrotate-check.txt")"; return; fi
  rot=$(find "$VOL_MNT/logs" -maxdepth 1 -newer "$m" -name 'api.log?*' 2>/dev/null | head -1)
  if [[ -n $rot ]]; then ok "the rotation made $rot"
  else ng "The rotation did not produce a rotated api.log file. The log is no longer rotated"; fi
  sleep 15
  sz=$(stat -c %s "$API_LOG" 2>/dev/null || echo 0); mt=$(stat -c %Y "$API_LOG" 2>/dev/null || echo 0)
  t=$(api_log_fd)
  if [[ $t == "$API_LOG" && $sz -gt 0 && $mt -gt $t0 ]]; then ok "after the rotation, new log lines go to $API_LOG ($sz bytes)"
  else ng "After the rotation the API still writes to '${t:-nothing}' and $API_LOG has ${sz} bytes. The rotation must make the API reopen its log (postrotate) or copy and truncate it"; fi
  check_deleted
}
check() {
  local n="${1:-}" cur t0
  [[ $n =~ ^[1-4]$ ]] || die "Give a lab number (1 to 4): sudo bash $0 check 1"
  need_root check
  installed || die "Not installed. First run: sudo bash $0 start $n"
  cur=$(cat "$STATE_DIR/current" 2>/dev/null || true)
  [[ $cur == "$n" ]] || die "The lab in progress is '${cur:-none}'. To check lab $n, first run: sudo bash $0 start $n"
  pass=0; fail=0
  echo "== Lab $n self-check (about 1 min) =="
  if systemctl is-active --quiet se-ts-004-api; then ok "upload API service running"
  else ng "The upload API service is stopped (stopping the service is not a fix)"; fi
  if systemctl is-active --quiet se-ts-004-load; then ok "load generator running"
  else ng "The load generator is stopped (cutting off requests is not a fix)"; fi
  check_basics
  t0=$(date +%s)
  "check$n"
  wait_windows 3 "$t0" 50 || true
  check_load_health 3 "$t0"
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
  echo "  Note: if you just changed a setting, make sure the service picked it up, then run check again."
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
  for u in "${UNITS[@]}"; do printf '  %-20s %s\n' "$u" "$(systemctl is-active "$u" 2>/dev/null || true)"; done
  printf '  %-20s %s\n' "$TIMER" "$(systemctl is-active "$TIMER" 2>/dev/null || true)"
  echo "Data volume: $(findmnt -rno SOURCE,TARGET "$VOL_MNT" 2>/dev/null || echo 'not mounted')"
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
  echo "Not removed: installed or upgraded packages (list kept as $PKG_REC_DIR/se-ts-lab-004-pkgs.changed.<time>.txt)"
  echo "To get the VM fully back to its earlier state, restore the VM snapshot after the cleanup."
  if [[ $yes != "-y" ]]; then
    read -r -p "Continue? [y/N] " ans
    [[ $ans == y || $ans == Y ]] || { echo "Cancelled."; exit 0; }
  fi
  local rec
  if [[ -s $STATE_DIR/pkgs.changed ]]; then
    rec="$PKG_REC_DIR/se-ts-lab-004-pkgs.changed.$(date +%Y%m%d-%H%M%S).txt"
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
