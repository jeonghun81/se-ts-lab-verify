#!/usr/bin/env bash
# =============================================================================
# SE-TS-005 lab "Calls to One Internal Service Are Slow or Fail"
#
#   sudo bash lab.sh setup        # install packages and the lab app (after a conflict check)
#   sudo bash lab.sh start 1      # start the lab 1 incident (runs setup first if needed)
#   sudo bash lab.sh check 1      # self-check: is the fix right? (exit 0 solved, 1 not yet, 2 usage error)
#   sudo bash lab.sh reset        # stop lab services, put the normal settings back (keeps the install)
#   sudo bash lab.sh status       # current state
#   sudo bash lab.sh cleanup      # remove only the files, services, addresses and rules this lab created (packages stay)
#
# OS     : Rocky Linux 10 (RHEL family, reference) / Ubuntu 26.04 LTS (Debian family)
# Caution: run on a dedicated lab VM only. Take a VM snapshot before you start.
#          The three pricing nodes are local addresses 10.250.5.11-13 on the loopback interface (lo).
#          The lab adds its own nftables table (inet se_ts_lab_005) and, in lab 4, a tc rule on lo.
#          It does not touch firewalld, ufw or any other firewall rule. cleanup removes only lab assets.
# Version: en-0.1 (2026-12-10). Reference: Rocky Linux 10.3, 4 vCPU, 4 GB RAM. Acceptance results: see Evidence
#          Ubuntu 26.04 support is still being verified
# =============================================================================
set -euo pipefail

LAB_ID="SE-TS-005"
LAB_VERSION="en-0.1"
APP_DIR=/opt/se-ts-lab-005
ETC_DIR=/etc/se-ts-lab-005
STATE_DIR=/var/lib/se-ts-lab-005
UNIT_DIR=/etc/systemd/system
LAB_USER=se-ts-lab-005
UNIT_FILES=(se-ts-005-net.service se-ts-005-pricing@.service se-ts-005-api.service se-ts-005-load.service)
NODES=(b1 b2 b3)
SERVICES=(se-ts-005-net se-ts-005-pricing@b1 se-ts-005-pricing@b2 se-ts-005-pricing@b3 se-ts-005-api se-ts-005-load)
LOGNAMES=(se-ts-005-api se-ts-005-load)
LOAD_LOG=/var/log/se-ts-005-load/load.log
UPSTREAM_LOG=/var/log/se-ts-005-api/upstream.log
POOL_FILE=$ETC_DIR/pricing_pool
DROPIN_DIR=$UNIT_DIR/se-ts-005-pricing@b1.service.d
DROPIN=$DROPIN_DIR/50-cpu-limit.conf
MARK=".se-ts-lab-005-owned"
LOG_ROOT=/var/log
LIB_ROOT=/var/lib
PKG_REC_DIR=/root
PORT=8085
BASE_URL="http://127.0.0.1:${PORT}"
PRICING_PORT=9105
LAB_TAG="SE-TS-005 lab"
NET_PREFIX=10.250.5
declare -A NODE_IP=([b1]=10.250.5.11 [b2]=10.250.5.12 [b3]=10.250.5.13)
NFT_FAMILY=inet
NFT_NAME=se_ts_lab_005
WORK_MS_STD=20
CONNECT_TIMEOUT_STD=3
READ_TIMEOUT_STD=5
LOAD_ARGS_STD="--rps 10"
MAX_P99=${MAX_P99:-0.5}
MAX_ONE=${MAX_ONE:-1.0}
UNIT_PATHS=(/etc/systemd/system /run/systemd/system /etc/systemd/system.control /run/systemd/system.control /run/systemd/transient /usr/lib/systemd/system /lib/systemd/system /usr/local/lib/systemd/system)

c_red() { printf '\033[31m%s\033[0m\n' "$*"; }
c_grn() { printf '\033[32m%s\033[0m\n' "$*"; }
c_ylw() { printf '\033[33m%s\033[0m\n' "$*"; }
info()  { printf '[lab] %s\n' "$*"; }
die()   { c_red "[lab] $*"; exit 2; }

need_root() { [[ $EUID -eq 0 ]] || die "root is required: sudo bash $0 $*"; }
installed() { [[ -f $STATE_DIR/installed && -f $STATE_DIR/$MARK ]]; }
all_unit_files() { printf '%s\n' "${UNIT_FILES[@]}"; }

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
port_in_use() { (exec 3<>"/dev/tcp/$1/$2") 2>/dev/null; }
exists() { [[ -e $1 || -L $1 ]]; }
lab_owned_file() { [[ -f $1 && ! -L $1 ]] && grep -q "$LAB_TAG" "$1" 2>/dev/null; }
nft_lab_exists() { nft list table "$NFT_FAMILY" "$NFT_NAME" >/dev/null 2>&1; }
lo_root_qdisc() { tc qdisc show dev lo 2>/dev/null | awk '/ root /{print $2, $3; exit}'; }

# ---------------------------------------------------------------- judge helpers (unit tested)
# one load log line. Args: line [target rps]. Output "OK text" / "NG text"
judge_load_line() {
  awk -v line="$1" -v want="${2:-}" -v mp="$MAX_P99" -v mo="$MAX_ONE" 'BEGIN{
    n=split(line, f, " "); for(i=1;i<=n;i++){ split(f[i], kv, "="); v[kv[1]]=kv[2] }
    m=split("target_rps window_s offered sent ok bad_gateway gateway_timeout error timeout skipped inflight p99_s max_s", req, " ")
    for (i=1;i<=m;i++) if (!(req[i] in v)) miss=1
    tr=v["target_rps"]+0; w=v["window_s"]+0; off=v["offered"]+0; se=v["sent"]+0; ok=v["ok"]+0
    bg=v["bad_gateway"]+0; gt=v["gateway_timeout"]+0; er=v["error"]+0; to=v["timeout"]+0; p99=v["p99_s"]+0; mx=v["max_s"]+0
    msg=sprintf("%d sent, %d ok, %d bad gateway (502), %d gateway timeout (504), %d other errors or timeouts, p99 %ss, slowest %ss", se, ok, bg, gt, er+to, v["p99_s"], v["max_s"])
    why=""
    if (miss || tr<=0) why=why " wrong log format"
    else {
      if (want != "" && tr != want+0) why=why " logged target rate differs from the lab value (" want "/s)"
      if (w < 9 || w > 11) why=why " window is not 10 s"
      if (off < tr*w*0.9) why=why " below the target rate"
      if (se < off*0.98) why=why " requests not sent (backlog)"
      if (ok+bg+gt+er+to < se*0.95) why=why " sent requests did not finish in the window"
      if (bg > 0) why=why " calls to pricing failed (502)"
      if (gt > 0) why=why " pricing answered too late (504)"
      if (er+to > 0) why=why " errors or timeouts"
      if (p99 > mp+0) why=why " p99 over " mp " s"
      if (mx > mo+0) why=why " requests over " mo " s"
    }
    if (why=="") print "OK " msg; else print "NG " msg " ->" why }'
}

# pricing pool file content. Args: file text (stdin). Output OK/NG
judge_pool() {
  awk -v want="$NET_PREFIX.11:$PRICING_PORT $NET_PREFIX.12:$PRICING_PORT $NET_PREFIX.13:$PRICING_PORT" '
    { sub(/#.*/, ""); gsub(/[ \t\r]/, ""); if ($0 != "") { n++; seen[$0]++; if (seen[$0] == 1) list = list " " $0 } }
    END {
      k=split(want, w, " "); why=""
      for (i=1;i<=k;i++) if (!(w[i] in seen)) why=why " " w[i] " is missing;"
      for (x in seen) { f=0; for (i=1;i<=k;i++) if (x==w[i]) f=1; if (!f) why=why " unknown node " x ";" }
      for (x in seen) if (seen[x] > 1) why=why " " x " is listed " seen[x] " times;"
      if (why == "") print "OK all three pricing nodes are in the pool:" list
      else { sub(/;$/, "", why); print "NG" why }
    }'
}

# LISTEN_ADDR of one node. Args: value node-ip
judge_listen() {
  local v="$1" ip="$2"
  case $v in
    "$ip") echo "OK listens on $ip" ;;
    0.0.0.0) echo "OK listens on all addresses (0.0.0.0); $ip alone is tighter" ;;
    127.*|localhost|::1) echo "NG listens on $v only: other hosts (and the orders API, which calls $ip) cannot connect" ;;
    "") echo "NG LISTEN_ADDR is empty" ;;
    *) echo "NG listens on $v, but the pool calls $ip" ;;
  esac
}

# CPU quota of a unit, value of CPUQuotaPerSecUSec. Args: value
judge_quota() {
  case $1 in
    infinity) echo "OK no CPU quota" ;;
    "") echo "NG cannot read the CPU quota" ;;
    *) echo "NG CPU quota is still set (CPUQuotaPerSecUSec=$1)" ;;
  esac
}

# rules in the lab nft table that drop or reject pricing traffic. Args: ruleset text (stdin)
judge_nft() {
  awk -v net="$NET_PREFIX." -v port="$PRICING_PORT" '
    /(drop|reject)/ && index($0, net) && (index($0, "dport " port) || !index($0, "dport")) { n++; sub(/^[ \t]+/, ""); s=s " [" $0 "]" }
    END { if (n) print "NG rule blocks pricing traffic:" s; else print "OK no rule blocks pricing traffic" }'
}

# tc qdiscs on lo. Args: text of tc qdisc show dev lo (stdin)
judge_tc() {
  awk '
    / (htb|tbf|netem|cake|hfsc|cbq|fq_codel|sfq|prio|drr|qfq) / { n++; sub(/^[ \t]+/, ""); s=s " [" $0 "]" }
    END { if (n) print "NG traffic shaping is still on lo:" s; else print "OK no traffic shaping on lo" }'
}

# per-node upstream results from upstream.log lines (stdin). Output one line per node: "node ok total slowest"
node_summary() {
  awk '{ for(i=1;i<=NF;i++){ split($i, kv, "="); v[kv[1]]=kv[2] }
         n=v["node"]; c[n]++; if (v["status"]=="200") ok[n]++; t=v["total_s"]+0; if (t>mx[n]) mx[n]=t }
       END { for (n in c) printf "%s %d %d %.3f\n", n, ok[n]+0, c[n], mx[n]+0 }' | sort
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
  if exists "$DROPIN" && ! lab_owned_file "$DROPIN"; then echo "drop-in without the lab tag, or a link: $DROPIN"; fi
}
assert_lab_owned() {
  local r
  r=$(lab_paths_report)
  [[ -z $r ]] || { while read -r l; do c_red "  $l"; done <<< "$r"; die "Files not created by the lab are in lab paths, so nothing was changed. Check the files above."; }
}

preflight() {
  local p f d n ip bad=0 q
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
      if exists "$d/$f.d"; then c_red "  drop-in config already exists: $d/$f.d"; bad=1; fi
    done
    if systemctl cat "$f" >/dev/null 2>&1 && ! exists "$UNIT_DIR/$f"; then
      c_red "  a unit with the same name exists elsewhere: $f"; bad=1
    fi
  done < <(all_unit_files)
  for n in "${NODES[@]}"; do
    for d in "${UNIT_PATHS[@]}"; do
      if exists "$d/se-ts-005-pricing@$n.service" || exists "$d/se-ts-005-pricing@$n.service.d"; then c_red "  unit config already exists: $d/se-ts-005-pricing@$n.service(.d)"; bad=1; fi
    done
  done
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
  if ! grep -qx "net lo" "$STATE_DIR/manifest" 2>/dev/null; then
    for ip in "${NODE_IP[@]}"; do
      if ip -o addr show 2>/dev/null | grep -qw "$ip"; then c_red "  address $ip is already in use on this VM"; bad=1; fi
    done
    if ip route show 2>/dev/null | grep -q "^$NET_PREFIX\."; then c_red "  a route to $NET_PREFIX.0/24 already exists"; bad=1; fi
  fi
  if command -v nft >/dev/null && nft_lab_exists && ! grep -qx "nft $NFT_FAMILY/$NFT_NAME" "$STATE_DIR/manifest" 2>/dev/null; then
    c_red "  nftables table $NFT_FAMILY $NFT_NAME already exists"; bad=1
  fi
  q=$(lo_root_qdisc)
  if [[ -n $q && $q != noqueue* ]] && ! grep -qx "tc lo" "$STATE_DIR/manifest" 2>/dev/null; then
    c_red "  the loopback interface already has a queueing rule ($q)"; bad=1
  fi
  if port_in_use 127.0.0.1 "$PORT" && ! systemctl is-active --quiet se-ts-005-api 2>/dev/null; then
    c_red "  another program is using 127.0.0.1:$PORT"; bad=1
  fi
  if ss -Hltn "sport = :$PRICING_PORT" 2>/dev/null | grep -q . && ! systemctl is-active --quiet se-ts-005-pricing@b1 2>/dev/null; then
    c_red "  another program is listening on port $PRICING_PORT"; bad=1
  fi
  [[ $bad -eq 0 ]] || die "Conflicts found, so nothing was installed or changed. Run this on a dedicated lab VM."
}

# ---------------------------------------------------------------- install
install_packages() {
  info "installing packages (${OS_PRETTY})"
  if [[ $OS_FAMILY == rhel ]]; then
    dnf -y install curl python3 iproute iproute-tc nftables tcpdump nmap-ncat procps-ng psmisc >/dev/null
  else
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq curl python3 iproute2 nftables tcpdump netcat-openbsd procps psmisc >/dev/null
  fi
  command -v nft >/dev/null && command -v tc >/dev/null && command -v ss >/dev/null && command -v curl >/dev/null || die "nft, tc, ss or curl is missing after the package install."
}

write_app() {
  mkdir -p "$APP_DIR"; touch "$APP_DIR/$MARK"
  cat > "$APP_DIR/pricing_lab.py" <<'PYEOF'
# -*- coding: utf-8 -*-
"""SE-TS-005 lab pricing service node (training only)
- One process per node (b1, b2, b3). Listens on --listen:--port.
- GET /health  : "ok" (no work)
- GET /price   : small JSON price, about --work-ms of CPU per request
- GET /catalog : about 200 KB JSON price list, twice the CPU of /price
"""
import argparse, json, socketserver, time
from http.server import BaseHTTPRequestHandler, HTTPServer

CATALOG = json.dumps([{"sku": f"SKU-{i:05d}", "price": round(10 + (i * 7919 % 9000) / 100, 2),
                       "currency": "EUR", "tier": "standard"} for i in range(2900)]).encode()


def burn(ms):
    end = time.thread_time() + ms / 1000.0
    x = 0
    while time.thread_time() < end:
        x += 1
    return x


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"
    node = "b0"
    work_ms = 20

    def reply(self, code, body, ctype="application/json"):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Pricing-Node", self.node)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        p = self.path.split("?")[0]
        if p == "/health":
            return self.reply(200, b"ok\n", "text/plain")
        if p == "/price":
            burn(self.work_ms)
            return self.reply(200, json.dumps({"node": self.node, "price": 42.5, "currency": "EUR"}).encode())
        if p == "/catalog":
            burn(self.work_ms * 2)
            return self.reply(200, CATALOG)
        self.reply(404, b'{"error": "not found"}')

    def log_message(self, *a):
        pass


class Server(socketserver.ThreadingMixIn, HTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 128


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--listen", required=True)
    ap.add_argument("--port", type=int, default=9105)
    ap.add_argument("--node", default="b0")
    ap.add_argument("--work-ms", type=float, default=20)
    a = ap.parse_args()
    H.node, H.work_ms = a.node, a.work_ms
    Server((a.listen, a.port), H).serve_forever()
PYEOF
  cat > "$APP_DIR/orders_api_lab.py" <<'PYEOF'
# -*- coding: utf-8 -*-
"""SE-TS-005 lab orders API (training only)
- GET /api/v1/quote   -> calls a pricing node GET /price
- GET /api/v1/catalog -> calls a pricing node GET /catalog (about 200 KB)
- GET /health         -> "ok" (no upstream call)
- Pricing nodes: one "address:port" per line in --pool, used in turn (round robin). The file is read again when it changes.
- No retry: if the chosen node fails, the request fails with 502 (504 when the read times out).
- One line per upstream call in --log:
  TIME node=ADDR:PORT path=/price status=CODE connect_s=S ttfb_s=S total_s=S bytes=N error=TEXT
"""
import argparse, http.client, itertools, os, socket, socketserver, threading, time
from http.server import BaseHTTPRequestHandler, HTTPServer

LOCK = threading.Lock()
POOL = {"mtime": None, "nodes": [], "cycle": None}
ARGS = None
LOGF = None


def pool_next():
    with LOCK:
        try:
            m = os.stat(ARGS.pool).st_mtime
        except OSError:
            m = None
        if m != POOL["mtime"]:
            nodes = []
            try:
                for line in open(ARGS.pool):
                    line = line.split("#")[0].strip()
                    if line:
                        h, _, p = line.rpartition(":")
                        nodes.append((h, int(p)))
            except (OSError, ValueError):
                nodes = []
            POOL.update(mtime=m, nodes=nodes, cycle=itertools.cycle(nodes) if nodes else None)
        return next(POOL["cycle"]) if POOL["cycle"] else None


def log(node, path, status, c, f, t, n, err):
    s = lambda v: "-" if v is None else f"{v:.3f}"
    line = (f"{time.strftime('%Y-%m-%dT%H:%M:%S')} node={node} path={path} status={status} "
            f"connect_s={s(c)} ttfb_s={s(f)} total_s={s(t)} bytes={n} error={err or '-'}\n")
    with LOCK:
        LOGF.write(line)
        LOGF.flush()


def upstream(path):
    node = pool_next()
    if node is None:
        log("-", path, 503, None, None, None, 0, "no-pricing-nodes")
        return 503, b'{"error": "no pricing nodes configured"}'
    name = f"{node[0]}:{node[1]}"
    t0 = time.monotonic(); c = f = None
    try:
        sock = socket.create_connection(node, timeout=ARGS.connect_timeout)
    except socket.timeout:
        t = time.monotonic() - t0
        log(name, path, 502, None, None, t, 0, "connect-timeout")
        return 502, b'{"error": "pricing: connect timeout"}'
    except OSError as e:
        t = time.monotonic() - t0
        log(name, path, 502, None, None, t, 0, "connect-" + (e.strerror or "error").lower().replace(" ", "-"))
        return 502, b'{"error": "pricing: connect failed"}'
    c = time.monotonic() - t0
    try:
        sock.settimeout(ARGS.read_timeout)
        conn = http.client.HTTPConnection(node[0], node[1])
        conn.sock = sock
        conn.request("GET", path)
        r = conn.getresponse()
        f = time.monotonic() - t0
        body = r.read()
        t = time.monotonic() - t0
        conn.close()
    except socket.timeout:
        t = time.monotonic() - t0
        log(name, path, 504, c, f, t, 0, "read-timeout")
        sock.close()
        return 504, b'{"error": "pricing: read timeout"}'
    except OSError as e:
        t = time.monotonic() - t0
        log(name, path, 502, c, f, t, 0, "read-" + (e.strerror or "error").lower().replace(" ", "-"))
        sock.close()
        return 502, b'{"error": "pricing: read failed"}'
    code = 200 if r.status == 200 else 502
    log(name, path, r.status, c, f, t, len(body), None if r.status == 200 else f"http-{r.status}")
    return code, body


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"

    def reply(self, code, body):
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        p = self.path.split("?")[0]
        if p == "/health":
            return self.reply(200, b'{"status": "ok"}')
        if p == "/api/v1/quote":
            return self.reply(*upstream("/price"))
        if p == "/api/v1/catalog":
            return self.reply(*upstream("/catalog"))
        self.reply(404, b'{"error": "not found"}')

    def log_message(self, *a):
        pass


class Server(socketserver.ThreadingMixIn, HTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 128


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8085)
    ap.add_argument("--pool", required=True)
    ap.add_argument("--connect-timeout", type=float, default=3)
    ap.add_argument("--read-timeout", type=float, default=5)
    ap.add_argument("--log", required=True)
    ARGS = ap.parse_args()
    LOGF = open(ARGS.log, "a")
    Server((ARGS.host, ARGS.port), H).serve_forever()
PYEOF
  cat > "$APP_DIR/load_lab.py" <<'PYEOF'
# -*- coding: utf-8 -*-
"""SE-TS-005 lab load generator (training only)
- Sends requests to the orders API at the target RPS and logs each 10 s window to $LOGS_DIRECTORY/load.log.
  request mix: quote 4/5, catalog 1/5
  format: epoch=SECONDS window_s=WINDOW target_rps=TARGET offered=DUE sent=SENT ok=2xx bad_gateway=502
          gateway_timeout=504 error=OTHER timeout=CLIENT_TIMEOUTS skipped=NOT_SENT inflight=WAITING p99_s=S max_s=S
"""
import argparse, os, sys, threading, time, urllib.error, urllib.request

LOCK = threading.Lock()
ST = dict(sent=0, ok=0, bad_gateway=0, gateway_timeout=0, error=0, timeout=0, skipped=0)
LAT = []
INFLIGHT = [0]
TARGET = [0.0]
MAX_INFLIGHT = 150


def done(k, dt):
    with LOCK:
        ST[k] += 1
        LAT.append(dt)
        INFLIGHT[0] -= 1


def req(url, i):
    t0 = time.time()
    path = "/api/v1/catalog" if i % 5 == 0 else "/api/v1/quote"
    try:
        urllib.request.urlopen(url + path, timeout=10).read()
        done("ok", time.time() - t0)
    except urllib.error.HTTPError as e:
        done({502: "bad_gateway", 504: "gateway_timeout"}.get(e.code, "error"), time.time() - t0)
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
                  f"sent={s['sent']} ok={s['ok']} bad_gateway={s['bad_gateway']} gateway_timeout={s['gateway_timeout']} "
                  f"error={s['error']} timeout={s['timeout']} skipped={s['skipped']} inflight={infl} "
                  f"p99_s={p99:.3f} max_s={(lat[-1] if lat else 0):.3f}\n")
        out.flush()


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", default="http://127.0.0.1:8085")
    ap.add_argument("--rps", type=float, default=10)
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
}

write_units() {
  local addrs="" ip
  for ip in "${NODE_IP[@]}"; do addrs+=" $ip"; done
  cat > "$UNIT_DIR/se-ts-005-net.service" <<EOF
# $LAB_TAG
[Unit]
Description=$LAB_ID lab addresses of the three pricing nodes on lo (training only)

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'for a in$addrs; do ip addr replace \$\$a/32 dev lo; done'
ExecStop=/bin/sh -c 'for a in$addrs; do ip addr del \$\$a/32 dev lo 2>/dev/null; done; true'
EOF
  cat > "$UNIT_DIR/se-ts-005-pricing@.service" <<EOF
# $LAB_TAG
[Unit]
Description=$LAB_ID lab pricing node %i (training only)
Requires=se-ts-005-net.service
After=se-ts-005-net.service

[Service]
EnvironmentFile=$ETC_DIR/pricing-%i.env
ExecStart=/usr/bin/python3 $APP_DIR/pricing_lab.py --listen \${LISTEN_ADDR} --port $PRICING_PORT --node %i --work-ms \${WORK_MS}
User=$LAB_USER
Group=$LAB_USER
Restart=always
RestartSec=2
EOF
  cat > "$UNIT_DIR/se-ts-005-api.service" <<EOF
# $LAB_TAG
[Unit]
Description=$LAB_ID lab orders API (training only)

[Service]
EnvironmentFile=$ETC_DIR/api.env
ExecStart=/usr/bin/python3 $APP_DIR/orders_api_lab.py --host 127.0.0.1 --port $PORT --pool $POOL_FILE --connect-timeout \${CONNECT_TIMEOUT_S} --read-timeout \${READ_TIMEOUT_S} --log $UPSTREAM_LOG
User=$LAB_USER
Group=$LAB_USER
LogsDirectory=se-ts-005-api
Restart=always
RestartSec=2
EOF
  cat > "$UNIT_DIR/se-ts-005-load.service" <<EOF
# $LAB_TAG
[Unit]
Description=$LAB_ID lab load generator (training only)
After=se-ts-005-api.service

[Service]
EnvironmentFile=$ETC_DIR/load.env
ExecStart=/usr/bin/python3 $APP_DIR/load_lab.py --url $BASE_URL \$LOAD_ARGS
DynamicUser=yes
LogsDirectory=se-ts-005-load
Restart=on-failure
EOF
  systemctl daemon-reload
}

write_pricing_env() {   # write_pricing_env NODE LISTEN_ADDR [NOTE]
  cat > "$ETC_DIR/pricing-$1.env" <<EOF
# pricing node $1 (after a change: systemctl restart se-ts-005-pricing@$1)
# LISTEN_ADDR: address this node listens on; the orders API calls ${NODE_IP[$1]}:$PRICING_PORT (see $POOL_FILE)
# WORK_MS    : CPU time per price lookup in ms (the app's real work; do not change)${3:+
# $3}
LISTEN_ADDR=$2
WORK_MS=$WORK_MS_STD
EOF
}
write_baseline_config() {
  local n
  mkdir -p "$ETC_DIR"; touch "$ETC_DIR/$MARK"
  cat > "$ETC_DIR/api.env" <<EOF
# orders API settings (after a change: systemctl restart se-ts-005-api)
# CONNECT_TIMEOUT_S: give up connecting to a pricing node after this many seconds
# READ_TIMEOUT_S   : give up waiting for the pricing answer after this many seconds
CONNECT_TIMEOUT_S=$CONNECT_TIMEOUT_STD
READ_TIMEOUT_S=$READ_TIMEOUT_STD
EOF
  cat > "$POOL_FILE" <<EOF
# pricing nodes the orders API calls in turn (read again when this file changes)
# all three are needed at peak load (capacity plan, ticket OPS-3002)
${NODE_IP[b1]}:$PRICING_PORT
${NODE_IP[b2]}:$PRICING_PORT
${NODE_IP[b3]}:$PRICING_PORT
EOF
  cat > "$ETC_DIR/load.env" <<EOF
# load settings (do not change during the labs)
LOAD_ARGS=$LOAD_ARGS_STD
EOF
  for n in "${NODES[@]}"; do write_pricing_env "$n" "${NODE_IP[$n]}"; done
  chmod 644 "$ETC_DIR"/*.env "$POOL_FILE"
}

# ---------------------------------------------------------------- network pieces (nft table, tc rule)
nft_baseline() {
  nft_lab_exists && nft delete table "$NFT_FAMILY" "$NFT_NAME"
  nft -f - <<EOF
table $NFT_FAMILY $NFT_NAME {
  comment "$LAB_TAG: pricing network rules"
  chain input {
    type filter hook input priority -10; policy accept;
    ip daddr $NET_PREFIX.0/24 tcp dport 22 drop comment "pricing nodes: no SSH on the service addresses"
  }
}
EOF
}
nft_down() { if nft_lab_exists; then nft delete table "$NFT_FAMILY" "$NFT_NAME"; fi; return 0; }
tc_lab_down() {
  if [[ -f $STATE_DIR/tc.on ]]; then
    case "$(lo_root_qdisc)" in htb\ 1:*) tc qdisc del dev lo root 2>/dev/null || true ;; esac
    rm -f "$STATE_DIR/tc.on"
  fi
  return 0
}
tc_lab_up() {   # lab 4: replies from pricing-b3 shaped to 2 Mbit/s (left over from a bandwidth test)
  touch "$STATE_DIR/tc.on"
  tc qdisc add dev lo root handle 1: htb default 10
  tc class add dev lo parent 1: classid 1:10 htb rate 20gbit quantum 60000
  tc class add dev lo parent 1: classid 1:20 htb rate 2mbit ceil 2mbit
  tc filter add dev lo parent 1: protocol ip prio 1 u32 match ip src "${NODE_IP[b3]}/32" match ip sport "$PRICING_PORT" 0xffff flowid 1:20
}
fw_signature() {   # firewall state outside the lab table: services and other nft tables
  local s
  for s in firewalld ufw nftables; do printf '%s=%s ' "$s" "$(systemctl is-active "$s" 2>/dev/null || true)"; done
  { nft list tables 2>/dev/null | grep -v " $NFT_NAME\$" || true; } | sort | tr '\n' ' '   # grep finds nothing on a host with no other tables
  echo
}

allowed_unit() { local f; while read -r f; do [[ $1 == "$UNIT_DIR/$f" ]] && return 0; done < <(all_unit_files); return 1; }
allowed_log()  { local n; for n in "${LOGNAMES[@]}"; do [[ $1 == "$n" ]] && return 0; done; return 1; }
clear_override_dirs() {   # drop-ins on the lab's own units (lab 3 file and any made with systemctl set-property / edit)
  local n d
  if lab_owned_file "$DROPIN"; then rm -f "$DROPIN"; fi
  [[ -d $DROPIN_DIR && ! -L $DROPIN_DIR ]] && rmdir "$DROPIN_DIR" 2>/dev/null
  for n in "${NODES[@]}" api load net; do
    for d in /etc/systemd/system.control /run/systemd/system.control; do
      case $n in b*) n="pricing@$n" ;; esac
      [[ -d $d/se-ts-005-$n.service.d && ! -L $d/se-ts-005-$n.service.d ]] && rm -rf "${d:?}/se-ts-005-$n.service.d"
    done
  done
  return 0
}
stop_all() {
  local u
  for u in se-ts-005-load se-ts-005-api se-ts-005-pricing@b1 se-ts-005-pricing@b2 se-ts-005-pricing@b3 se-ts-005-net; do
    systemctl stop "$u.service" >/dev/null 2>&1 || true
  done
}

# shellcheck disable=SC2120
cleanup_assets() {
  local keep="${1:-}" kind path u n
  [[ -f $STATE_DIR/manifest ]] || return 0
  stop_all
  while read -r kind path; do
    case $kind in
      unit)
        if ! allowed_unit "$path" || [[ -L $path ]]; then c_ylw "  [lab] skipped, does not match the record: $kind $path"; continue; fi
        [[ -e $path ]] || continue
        if ! grep -q "$LAB_TAG" "$path"; then c_ylw "  [lab] not removed, no lab tag: $path"; continue; fi
        u=$(basename "$path")
        rm -f "$path"
        systemctl reset-failed "$u" >/dev/null 2>&1 || true ;;
      dropin)
        [[ $path == "$DROPIN" ]] || { c_ylw "  [lab] skipped, does not match the record: $kind $path"; continue; }
        clear_override_dirs ;;
      logname)
        n=$path
        if ! allowed_log "$n"; then c_ylw "  [lab] skipped, does not match the record: $kind $n"; continue; fi
        rm -rf "${LOG_ROOT:?}/private/$n" "${LIB_ROOT:?}/private/$n"
        [[ -L $LOG_ROOT/$n ]] && rm -f "$LOG_ROOT/$n"
        [[ -L $LIB_ROOT/$n ]] && rm -f "$LIB_ROOT/$n"
        [[ -d $LOG_ROOT/$n && ! -L $LOG_ROOT/$n ]] && rm -rf "${LOG_ROOT:?}/$n"
        [[ -d $LIB_ROOT/$n && ! -L $LIB_ROOT/$n ]] && rm -rf "${LIB_ROOT:?}/$n" ;;
      nft)
        [[ $path == "$NFT_FAMILY/$NFT_NAME" ]] || { c_ylw "  [lab] skipped, does not match the record: $kind $path"; continue; }
        nft_down ;;
      tc)
        [[ $path == lo ]] || { c_ylw "  [lab] skipped, does not match the record: $kind $path"; continue; }
        tc_lab_down ;;
      net)
        [[ $path == lo ]] || { c_ylw "  [lab] skipped, does not match the record: $kind $path"; continue; }
        for u in "${NODE_IP[@]}"; do ip addr del "$u/32" dev lo 2>/dev/null || true; done ;;
      dir)
        case $path in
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
  preflight
  if ! getent passwd "$LAB_USER" >/dev/null 2>&1; then
    manifest_once user "$LAB_USER"
    useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$LAB_USER"
  fi
  manifest_once dir "$APP_DIR"; write_app
  manifest_once dir "$ETC_DIR"; write_baseline_config
  while read -r f; do manifest_once unit "$UNIT_DIR/$f"; done < <(all_unit_files)
  manifest_once dropin "$DROPIN"
  for n in "${LOGNAMES[@]}"; do manifest_once logname "$n"; done
  manifest_once net lo
  manifest_once nft "$NFT_FAMILY/$NFT_NAME"
  manifest_once tc lo
  write_units
  nft_baseline
  trap - EXIT
  echo "lab=$LAB_ID version=$LAB_VERSION os=$OS_FAMILY date=$(date -Is)" > "$STATE_DIR/installed"
  rm -f "$STATE_DIR/setup-failed"
  c_grn "[lab] setup done ($LAB_ID lab $LAB_VERSION)."
  info "$(wc -l < "$STATE_DIR/pkgs.changed") packages were installed or changed by this setup (list: $STATE_DIR/pkgs.changed)"
  info "cleanup does not remove packages. To get the VM fully back, restore the snapshot."
}

# ---------------------------------------------------------------- scenarios
prepare_baseline() {
  local u
  assert_lab_owned
  stop_all
  clear_override_dirs
  write_baseline_config
  write_units
  tc_lab_down
  nft_baseline
  { : > "$LOAD_LOG"; } 2>/dev/null || true     # the log dirs exist only after the first start
  { : > "$UPSTREAM_LOG"; } 2>/dev/null || true
  rm -f "$STATE_DIR/check.state"
  for u in "${SERVICES[@]}"; do systemctl reset-failed "$u.service" >/dev/null 2>&1 || true; done
}
start_services() {
  local i n
  systemctl start se-ts-005-net
  for n in "${NODES[@]}"; do systemctl start "se-ts-005-pricing@$n"; done
  systemctl start se-ts-005-api
  for i in $(seq 30); do curl -fs "$BASE_URL/health" >/dev/null 2>&1 && break; sleep 0.5; done
  systemctl start se-ts-005-load
}
reset() {
  need_root reset
  installed || die "Not installed."
  prepare_baseline
  rm -f "$STATE_DIR/current"
  c_grn "[lab] back to the normal state (all lab services stopped, normal settings and rules)."
}
start() {
  local n="${1:-}" MSG
  [[ $n =~ ^[1-4]$ ]] || die "Give a lab number (1 to 4): sudo bash $0 start 1"
  need_root start
  installed || setup
  prepare_baseline
  case $n in
    1)
      nft add rule "$NFT_FAMILY" "$NFT_NAME" input ip daddr "${NODE_IP[b3]}" tcp dport "$PRICING_PORT" tcp flags syn drop comment '"OPS-3171 maintenance: drain pricing-b3 before patching"'
      start_services
      MSG="Report: about one in three order requests hangs for 3 seconds and then fails with 502. Calls to other internal services are fine. Yesterday the pricing team patched node pricing-b3 (ticket OPS-3171) and says it is back."
      ;;
    2)
      write_pricing_env b2 127.0.0.1 "OPS-3164 hardening (2026-12-09): services listen on localhost only"
      start_services
      MSG="Report: some order requests fail at once with 502; the others are fast. The pricing team says all three nodes are up and their health checks on each node are green."
      ;;
    3)
      mkdir -p "$DROPIN_DIR"
      cat > "$DROPIN" <<EOF
# $LAB_TAG
# OPS-3180 (2026-12-09): cap the nightly batch job at 12% CPU
[Service]
CPUQuota=12%
EOF
      systemctl daemon-reload
      start_services
      MSG="Report: some order requests take several times longer than usual (up to about half a second instead of about 20 ms); the others are fast. Nothing was deployed today. Last night the platform team changed CPU limits for a batch job (ticket OPS-3180)."
      ;;
    4)
      start_services
      tc_lab_up
      MSG="Report: price lists (/api/v1/catalog) often take about a second; single quotes are mostly fine and nothing fails. A network bandwidth test ran on this host last week (ticket OPS-3188)."
      ;;
  esac
  fw_signature > "$STATE_DIR/fw.sig"
  echo "$n" > "$STATE_DIR/current"
  echo
  c_ylw "== Lab $n started =="
  echo "$MSG"
  echo "Orders API: $BASE_URL   Pricing nodes: $(tr '\n' ' ' < <(grep -v '^#' "$POOL_FILE"))"
  echo "Upstream log (one line per pricing call): $UPSTREAM_LOG"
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
env_val() { sed -n "s/^$2=//p" "$1" 2>/dev/null | tail -1; }

check_basics() {
  local r n v cmd ip
  r=$(judge_pool < "$POOL_FILE" 2>/dev/null || echo "NG cannot read $POOL_FILE")
  if [[ $r == OK* ]]; then ok "${r#OK }"
  else ng "pricing pool:${r#NG}. All three nodes are needed at peak load; taking a node out only hides the problem"; fi
  v="$(env_val "$ETC_DIR/api.env" CONNECT_TIMEOUT_S)/$(env_val "$ETC_DIR/api.env" READ_TIMEOUT_S)"
  cmd=$(running_cmdline se-ts-005-api || true); cmd=" ${cmd% } "
  if [[ $v != "$CONNECT_TIMEOUT_STD/$READ_TIMEOUT_STD" || $cmd != *" --connect-timeout $CONNECT_TIMEOUT_STD "* || $cmd != *" --read-timeout $READ_TIMEOUT_STD "* ]]; then
    ng "The orders API timeouts were changed (expected connect $CONNECT_TIMEOUT_STD s / read $READ_TIMEOUT_STD s, file now ${v}). Changing timeouts moves the symptom, it does not fix the cause"
  else ok "orders API timeouts unchanged (connect $CONNECT_TIMEOUT_STD s, read $READ_TIMEOUT_STD s)"; fi
  for n in "${NODES[@]}"; do
    v=$(env_val "$ETC_DIR/pricing-$n.env" WORK_MS)
    cmd=$(running_cmdline "se-ts-005-pricing@$n" || true)
    if [[ $v != "$WORK_MS_STD" || " $cmd " != *" --work-ms $WORK_MS_STD "* ]]; then ng "pricing-$n WORK_MS was changed (expected $WORK_MS_STD). That is the app's real work, not a setting to tune away"; fi
  done
  for ip in "${NODE_IP[@]}"; do
    ip -o addr show dev lo 2>/dev/null | grep -qw "$ip" || ng "pricing address $ip is missing on lo (se-ts-005-net)"
  done
  if [[ "$(fw_signature)" == "$(cat "$STATE_DIR/fw.sig" 2>/dev/null)" ]]; then ok "firewall services and other nftables tables unchanged"
  else ng "The host firewall changed since the lab started (before: $(cat "$STATE_DIR/fw.sig" 2>/dev/null) / now: $(fw_signature)). Turning off or flushing the firewall is not a fix"; fi
  if nft list chain "$NFT_FAMILY" "$NFT_NAME" input 2>/dev/null | grep -q 'pricing nodes: no SSH'; then ok "the lab's normal pricing rule (no SSH on the service addresses) is still there"
  else ng "The lab's normal pricing rule 'no SSH on the service addresses' is gone (table $NFT_FAMILY $NFT_NAME). Remove only the rule that causes the problem"; fi
}
check_nft() {
  local r
  r=$(nft list table "$NFT_FAMILY" "$NFT_NAME" 2>/dev/null | judge_nft)
  if [[ $r == OK* ]]; then ok "${r#OK }"; else ng "${r#NG }"; fi
}
check_listen() {
  local n r v
  for n in "${NODES[@]}"; do
    v=$(env_val "$ETC_DIR/pricing-$n.env" LISTEN_ADDR)
    r=$(judge_listen "$v" "${NODE_IP[$n]}")
    if [[ $r != OK* ]]; then ng "pricing-$n: ${r#NG }"; continue; fi
    if ss -Hltn "sport = :$PRICING_PORT" 2>/dev/null | awk '{print $4}' | grep -qE "^(${NODE_IP[$n]//./\\.}|0\.0\.0\.0|\*|\[::\]):$PRICING_PORT$"; then
      ok "pricing-$n ${r#OK } and is reachable on ${NODE_IP[$n]}:$PRICING_PORT"
    else ng "pricing-$n is not listening on ${NODE_IP[$n]}:$PRICING_PORT (did you restart it after the change?)"; fi
  done
}
check_quota() {
  local n r
  for n in "${NODES[@]}"; do
    r=$(judge_quota "$(systemctl show -p CPUQuotaPerSecUSec --value "se-ts-005-pricing@$n" 2>/dev/null)")
    if [[ $r == OK* ]]; then ok "pricing-$n: ${r#OK }"; else ng "pricing-$n: ${r#NG }"; fi
  done
}
check_tc() {
  local r
  r=$(tc qdisc show dev lo 2>/dev/null | judge_tc)
  if [[ $r == OK* ]]; then ok "${r#OK }"; else ng "${r#NG }"; fi
}
check_nodes_serving() {   # every node answered with 200 in the upstream log since T, and none failed
  local since="$1" lines s n okc tot mx
  lines=$(awk -v t="$(date -d "@$since" +%Y-%m-%dT%H:%M:%S)" '$1 >= t' "$UPSTREAM_LOG" 2>/dev/null | node_summary)
  for n in "${NODE_IP[@]}"; do
    s=$(grep "^$n:$PRICING_PORT " <<< "$lines" || true)
    if [[ -z $s ]]; then ng "no call went to $n:$PRICING_PORT during the check ($UPSTREAM_LOG)"; continue; fi
    read -r _ okc tot mx <<< "$s"
    if [[ $okc -eq $tot ]]; then ok "$n: $okc/$tot calls ok, slowest ${mx}s"
    else ng "$n: only $okc of $tot calls ok during the check"; fi
  done
}
check_load_health() {   # check_load_health MIN_WINDOWS SINCE_EPOCH
  local want got cmd lines r i=0 bad=0 since="$2" need="$1" wrps
  want="$LOAD_ARGS_STD"
  got=$(env_val "$ETC_DIR/load.env" LOAD_ARGS)
  if [[ $got != "$want" ]]; then ng "The load settings were changed (expected: $want / now: ${got:-none}). Sending fewer requests is not a fix"; return; fi
  cmd=$(running_cmdline se-ts-005-load || true); cmd=" ${cmd% } "
  if [[ $cmd != *" $want "* ]]; then ng "The running load generator has different arguments (expected: $want). Undo the change and restart se-ts-005-load"; return; fi
  [[ $want =~ --rps\ ([0-9.]+) ]] && wrps=${BASH_REMATCH[1]}
  lines=$(awk -v t="$since" -F'[= ]' '$1=="epoch" && $3=="window_s" && $2-$4>=t' "$LOAD_LOG" 2>/dev/null || true)
  if [[ $(grep -c . <<< "$lines") -lt $need ]]; then ng "Only $(grep -c . <<< "$lines") load windows were logged during the check (${need} needed, $LOAD_LOG)"; return; fi
  while read -r l; do
    [[ -n $l ]] || continue
    i=$((i+1)); r=$(judge_load_line "$l" "$wrps")
    if [[ $r != OK* ]]; then bad=$((bad+1)); ng "load window $i: ${r#NG }"; fi
  done <<< "$lines"
  [[ $bad -eq 0 ]] && ok "all $i load windows were clean (no 502/504, p99 ${MAX_P99} s or less, none over ${MAX_ONE} s): last ${r#OK }"
}
wait_windows() {   # wait until N load windows were logged after epoch T
  local n="$1" t="$2" end=$(( $(date +%s) + ${3:-60} ))
  while (( $(date +%s) < end )); do
    [[ $(awk -v t="$t" -F'[= ]' '$1=="epoch" && $3=="window_s" && $2-$4>=t' "$LOAD_LOG" 2>/dev/null | wc -l) -ge $n ]] && return 0
    sleep 2
  done
  return 1
}

check1() { check_nft; }
check2() { check_listen; }
check3() {
  check_quota
  if exists "$DROPIN"; then ng "The OPS-3180 drop-in is still there: $DROPIN"; fi
}
check4() { check_tc; }
check() {
  local n="${1:-}" cur t0 u
  [[ $n =~ ^[1-4]$ ]] || die "Give a lab number (1 to 4): sudo bash $0 check 1"
  need_root check
  installed || die "Not installed. First run: sudo bash $0 start $n"
  cur=$(cat "$STATE_DIR/current" 2>/dev/null || true)
  [[ $cur == "$n" ]] || die "The lab in progress is '${cur:-none}'. To check lab $n, first run: sudo bash $0 start $n"
  pass=0; fail=0
  echo "== Lab $n self-check (about 1 min) =="
  for u in se-ts-005-api se-ts-005-pricing@b1 se-ts-005-pricing@b2 se-ts-005-pricing@b3 se-ts-005-load; do
    if systemctl is-active --quiet "$u"; then :; else ng "$u is stopped (stopping a service is not a fix)"; fi
  done
  [[ $fail -eq 0 ]] && ok "orders API, three pricing nodes and the load generator are running"
  check_basics
  "check$n"
  t0=$(date +%s)
  wait_windows 3 "$t0" 50 || true
  check_nodes_serving "$t0"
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
  echo "$LAB_ID lab $LAB_VERSION"
  echo "OS: $OS_PRETTY (family=$OS_FAMILY, target version=$OS_TARGET; acceptance status: see Evidence)"
  if installed; then echo "Installed: $(cat "$STATE_DIR/installed")"; else echo "Installed: no"; fi
  echo "Lab in progress: $(cat "$STATE_DIR/current" 2>/dev/null || echo none)"
  for u in "${SERVICES[@]}"; do printf '  %-24s %s\n' "$u" "$(systemctl is-active "$u" 2>/dev/null || true)"; done
  echo "Pricing addresses on lo: $(ip -o -4 addr show dev lo 2>/dev/null | awk '{print $4}' | { grep "^$NET_PREFIX\." || true; } | tr '\n' ' ')"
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
  echo "Not removed: installed or upgraded packages (list kept as $PKG_REC_DIR/se-ts-lab-005-pkgs.changed.<time>.txt)"
  echo "To get the VM fully back to its earlier state, restore the VM snapshot after the cleanup."
  if [[ $yes != "-y" ]]; then
    read -r -p "Continue? [y/N] " ans
    [[ $ans == y || $ans == Y ]] || { echo "Cancelled."; exit 0; }
  fi
  local rec
  if [[ -s $STATE_DIR/pkgs.changed ]]; then
    rec="$PKG_REC_DIR/se-ts-lab-005-pkgs.changed.$(date +%Y%m%d-%H%M%S).txt"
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
    version) echo "$LAB_ID lab $LAB_VERSION" ;;
    *)       usage; exit 2 ;;
  esac
fi
