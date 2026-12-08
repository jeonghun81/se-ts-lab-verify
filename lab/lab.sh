#!/usr/bin/env bash
# =============================================================================
# SE-TS-001 실습 랩 — "CPU 사용률이 높고 응답이 느리다"
#
#   sudo bash lab.sh setup        # 패키지·실습 앱 설치 (충돌 검사 후 진행)
#   sudo bash lab.sh start 1      # 실습 1 장애 재현 (설치 전이면 setup부터)
#   sudo bash lab.sh check 1      # 조치가 정답과 같은지 자가 확인 (성공 0, 실패 1, 사용 오류 2)
#   sudo bash lab.sh reset        # 실습 서비스를 멈추고 정상 설정으로 되돌림 (설치는 유지)
#   sudo bash lab.sh status       # 현재 상태
#   sudo bash lab.sh cleanup      # 이 랩이 만든 파일·서비스만 정리 (패키지는 지우지 않음)
#
# 지원 OS: Rocky Linux 10 (RHEL 계열, 기본) / Ubuntu 26.04 LTS (Debian 계열)
# 주의   : 실습 전용 VM에서만 실행하세요. 시작 전에 VM 스냅샷을 떠 두세요.
#          VM을 실습 전 상태로 완전히 되돌리는 방법은 스냅샷 복원뿐입니다.
#          cleanup은 랩이 만든 자산만 지우며, 설치·업그레이드된 패키지는 그대로 둡니다.
#          앱은 127.0.0.1:8080 에만 열리며 방화벽 설정은 바꾸지 않습니다.
# 버전   : v0.5 (2026-12-07) — 기준 환경 Rocky Linux 10.3, vCPU 4. 인수시험 결과는 Evidence 참조
#          Ubuntu 26.04는 추가 지원 검증 대상
# =============================================================================
set -euo pipefail

LAB_VERSION="0.5"
APP_DIR=/opt/se-ts-lab
ETC_DIR=/etc/se-ts-lab
STATE_DIR=/var/lib/se-ts-lab
UNIT_DIR=/etc/systemd/system
UNITS=(se-ts-order-api se-ts-load se-ts-batch)
# systemd DynamicUser 서비스별 로그 디렉터리 (서비스마다 따로 둠)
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
# systemctl set-property 가 만드는 드롭인 (런타임 / 영구)
CTRL_DIRS=(/run/systemd/system.control /etc/systemd/system.control)
# 유닛 파일이 놓일 수 있는 위치 (이 중 어디에든 같은 이름이 있으면 충돌)
UNIT_PATHS=(/etc/systemd/system /run/systemd/system /etc/systemd/system.control /run/systemd/system.control /run/systemd/transient /usr/lib/systemd/system /lib/systemd/system /usr/local/lib/systemd/system)

c_red() { printf '\033[31m%s\033[0m\n' "$*"; }
c_grn() { printf '\033[32m%s\033[0m\n' "$*"; }
c_ylw() { printf '\033[33m%s\033[0m\n' "$*"; }
info()  { printf '[lab] %s\n' "$*"; }
die()   { c_red "[lab] $*"; exit 2; }

need_root() { [[ $EUID -eq 0 ]] || die "root 권한이 필요합니다: sudo bash $0 $*"; }
installed() { [[ -f $STATE_DIR/installed && -f $STATE_DIR/$MARK ]]; }

# ---------------------------------------------------------------- OS 판별
detect_os() {
  [[ -r /etc/os-release ]] || die "/etc/os-release 가 없습니다. 지원하지 않는 OS입니다."
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_PRETTY="${PRETTY_NAME:-$ID}"
  case " ${ID:-} ${ID_LIKE:-} " in
    *" rhel "*|*" rocky "*|*" fedora "*|*" centos "*|*" almalinux "*) OS_FAMILY=rhel ;;
    *" debian "*|*" ubuntu "*) OS_FAMILY=debian ;;
    *) die "지원하지 않는 OS입니다: ${OS_PRETTY}" ;;
  esac
  case "${ID}:${VERSION_ID:-}" in
    rocky:10*|ubuntu:26.04*) OS_TARGET=yes ;;   # 지원 대상 버전인지일 뿐, 인수시험 통과를 뜻하지 않음
    *) OS_TARGET=no ;;
  esac
  command -v systemctl >/dev/null || die "systemd가 필요합니다."
}

pkg_snapshot() {
  if [[ $OS_FAMILY == rhel ]]; then rpm -qa --qf '%{NAME} %{VERSION}-%{RELEASE}.%{ARCH}\n' | sort -u
  else dpkg-query -W -f='${db:Status-Abbrev} ${Package} ${Version}\n' | awk '$1=="ii"{print $2, $3}' | sort -u; fi
}

# ---------------------------------------------------------------- 자산 목록(manifest)
# 랩이 만든 것만 기록하고, cleanup은 이 목록에 있는 것만 지운다.
manifest_add() { mkdir -p "$STATE_DIR"; echo "$1 $2" >> "$STATE_DIR/manifest"; }

port_in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; }

exists() { [[ -e $1 || -L $1 ]]; }   # 끊어진 심볼릭 링크도 "있음"으로 본다

# 랩이 만든 드롭인인지: 심볼릭 링크가 아닌 일반 파일이고 랩 표시가 있어야 함
lab_owned_dropin() { [[ -f $1 && ! -L $1 ]] && grep -q "$LAB_TAG" "$1" 2>/dev/null; }
# systemctl set-property 가 랩 서비스에 만든 CPUQuota 파일인지: 일반 파일, set-property 머리말, CPUQuota 외 설정 없음
setprop_cpuquota_file() {
  [[ -f $1 && ! -L $1 ]] || return 1
  grep -q 'set-property' "$1" 2>/dev/null || return 1
  ! grep -vE '^[[:space:]]*(#.*)?$|^\[Service\]$|^CPUQuota=' "$1" | grep -q .
}
# start·reset 전에: 랩이 쓰는 경로가 여전히 랩 소유인지 확인. 아니면 아무것도 바꾸지 않고 중단
assert_lab_owned() {
  local p u bad=0
  for p in "$APP_DIR" "$ETC_DIR" "$STATE_DIR"; do
    if [[ -L $p ]] || { exists "$p" && [[ ! -f $p/$MARK ]]; }; then c_red "  랩 소유가 아닌 경로: $p"; bad=1; fi
  done
  for u in "${UNITS[@]}"; do
    if exists "$UNIT_DIR/$u.service" && ! lab_owned_dropin "$UNIT_DIR/$u.service"; then c_red "  랩 소유가 아닌 서비스 파일: $UNIT_DIR/$u.service"; bad=1; fi
  done
  if [[ -L $DROPIN_DIR ]] || { exists "$DROPIN_DIR" && [[ ! -d $DROPIN_DIR ]]; }; then c_red "  드롭인 디렉터리가 일반 디렉터리가 아님: $DROPIN_DIR"; bad=1; fi
  if exists "$DROPIN_FILE" && ! lab_owned_dropin "$DROPIN_FILE"; then c_red "  랩 표시가 없거나 링크인 드롭인: $DROPIN_FILE"; bad=1; fi
  [[ $bad -eq 0 ]] || die "랩이 만들지 않은 파일이 랩 경로에 있어 아무것도 바꾸지 않았습니다. 위 파일을 확인하세요."
}

preflight() {
  # 이미 있는 것을 덮어쓰거나 지우지 않는다. 랩이 만든 것이 아닌 같은 이름의 자산이 하나라도 있으면 중단
  local p u n d bad=0
  for p in "$APP_DIR" "$ETC_DIR" "$STATE_DIR"; do
    if [[ -L $p ]]; then c_red "  심볼릭 링크로 된 경로: $p"; bad=1
    elif exists "$p" && [[ ! -f $p/$MARK ]]; then c_red "  이미 있는 경로: $p (이 랩이 만든 것이 아님)"; bad=1; fi
  done
  for u in "${UNITS[@]}"; do
    for d in "${UNIT_PATHS[@]}"; do
      if exists "$d/$u.service"; then
        if [[ $d == "$UNIT_DIR" && ! -L $d/$u.service ]] && grep -q "$LAB_TAG" "$d/$u.service" 2>/dev/null; then :
        else c_red "  이미 있는 서비스 파일: $d/$u.service"; bad=1; fi
      fi
      if exists "$d/$u.service.d"; then
        # 랩이 남긴 빈 드롭인 디렉터리나 랩 드롭인만 있는 경우가 아니면 충돌
        if [[ $d == "$UNIT_DIR" && $u == se-ts-order-api && -d $d/$u.service.d && ! -L $d/$u.service.d ]] \
           && [[ -z $(find "$d/$u.service.d" -mindepth 1 ! -path "$DROPIN_FILE" 2>/dev/null) ]] \
           && { ! exists "$DROPIN_FILE" || lab_owned_dropin "$DROPIN_FILE"; }; then :
        else c_red "  이미 있는 드롭인 설정: $d/$u.service.d"; bad=1; fi
      fi
    done
    if systemctl cat "$u.service" >/dev/null 2>&1 && ! exists "$UNIT_DIR/$u.service"; then
      c_red "  같은 이름의 서비스가 다른 위치에 있음: $u.service"; bad=1
    fi
  done
  for n in "${LOGNAMES[@]}"; do
    for p in "$LOG_ROOT/$n" "$LIB_ROOT/$n" "$LOG_ROOT/private/$n" "$LIB_ROOT/private/$n"; do
      if exists "$p" && ! grep -qx "logname $n" "$STATE_DIR/manifest" 2>/dev/null; then
        c_red "  이미 있는 로그·상태 경로: $p"; bad=1
      fi
    done
  done
  if port_in_use && ! systemctl is-active --quiet se-ts-order-api 2>/dev/null; then
    c_red "  127.0.0.1:$PORT 를 다른 프로그램이 쓰고 있습니다"; bad=1
  fi
  [[ $bad -eq 0 ]] || die "충돌이 있어 설치하지 않았습니다. 아무것도 바꾸지 않았습니다. 실습 전용 VM에서 실행하세요."
}

# ---------------------------------------------------------------- 설치
install_packages() {
  info "패키지 설치 (${OS_PRETTY})"
  if [[ $OS_FAMILY == rhel ]]; then
    dnf -y install sysstat curl python3 procps-ng strace >/dev/null
    dnf -y install perf >/dev/null || c_ylw "[lab] perf 설치 실패 — perf 단계는 건너뛸 수 있습니다."
  else
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq sysstat curl python3 procps strace >/dev/null
    apt-get install -y -qq linux-perf >/dev/null 2>&1 \
      || apt-get install -y -qq "linux-tools-$(uname -r)" linux-tools-common >/dev/null 2>&1 \
      || c_ylw "[lab] perf 설치 실패 — perf 단계는 건너뛸 수 있습니다."
  fi
}

write_app() {
  mkdir -p "$APP_DIR"; touch "$APP_DIR/$MARK"
  cat > "$APP_DIR/order_api_lab.py" <<'PYEOF'
# -*- coding: utf-8 -*-
"""SE-TS-001 실습용 주문 API (교육용, 운영 사용 금지)
- 워커 프로세스 N개가 SO_REUSEPORT로 같은 포트를 받는다 (요청을 한 번에 하나씩 처리하는 동기 워커).
- POST /api/v1/orders  : delivery_memo 입력값을 정규식으로 검사 (통과 201, 불허 400)
- GET  /api/v1/report  : 정상이지만 CPU를 수십 ms 쓰는 집계 요청
- GET  /api/v1/products: 가벼운 조회
- 접근 로그: $LOGS_DIRECTORY/access.log
  형식: 시각 메서드 경로 채널 상태 워커안처리시간(초)
"""
import argparse, json, os, re, socket, sys, time
from http.server import BaseHTTPRequestHandler, HTTPServer

PATTERNS = {
    "v2.14.0": re.compile(r'^([0-9A-Za-z가-힣]+\s?)*$'),
    "fixed":   re.compile(r'^[0-9A-Za-z가-힣]+(?:\s[0-9A-Za-z가-힣]+)*\s?$'),
    "none":    None,
}
PATTERN = None
LOG = sys.stdout


class H(BaseHTTPRequestHandler):
    timeout = 10   # 요청을 보내지 않는 연결에 워커가 묶여 있지 않도록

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
"""SE-TS-001 실습용 부하 발생기 (교육용)
- 목표 RPS(초당 요청 수)에 맞춰 요청을 보내고, 10초마다 그 구간의 결과를 $LOGS_DIRECTORY/load.log 에 남긴다.
  형식: epoch=초 window_s=구간길이 target_rps=목표 offered=보내야 했던 건수(=sent+skipped)
        sent=실제로 보낸 건수 ok=2xx rejected=4xx exp400=그중 의도한 거절(제휴몰 B 형식 → 400) error=5xx·연결실패 timeout=시간초과
        skipped=대기 중 요청이 상한(150)을 넘어 보내지 못한 건수 inflight=기록 시점에 응답을 기다리는 건수
        avg_s=완료된 요청의 평균 응답 시간
  ok·rejected 등 완료 건수는 그 구간에 '끝난' 요청 수라서, 앞 구간에 보낸 요청이 섞일 수 있다.
"""
import argparse, json, os, sys, threading, time, urllib.error, urllib.request

GOOD_MEMO = "문 앞에 놓아 주세요"
BAD_MEMO = "부재시경비실에맡겨주세요항상감사합니다문앞에놓아주시#B1029"
MODE = "orders"
LOCK = threading.Lock()
ST = dict(sent=0, ok=0, rejected=0, exp400=0, error=0, timeout=0, skipped=0, t=0.0)
INFLIGHT = [0]
TARGET = [0.0]
MAX_INFLIGHT = 150   # 동시에 기다리는 요청 상한. 넘으면 보내지 않고 skipped로 센다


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
        if bad and e.code == 400:   # 시나리오가 의도한 거절(제휴몰 B 형식 입력 → 400)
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
    ap.add_argument("--seconds", type=int, default=0, help="0이면 계속")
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
        # 목표 시각표(t0 + i/rps)에 맞춰 보낸다. 늦어지면 쉬지 않고 따라잡는다
        delay = t0 + i / a.rps - time.time()
        if delay > 0:
            time.sleep(delay)
PYEOF

  cat > "$APP_DIR/batch_job.sh" <<'SHEOF'
#!/usr/bin/env bash
# SE-TS-001 실습용 배치 작업 (교육용)
# 20 MiB(20,971,520 바이트)를 BLOCK_SIZE 단위로 복사하고, 1회 결과를 기록한다.
# 쓰기는 페이지 캐시까지의 완료 시간이며 디스크 영속 저장(fsync) 시간은 포함하지 않는다.
set -u
TOTAL=20971520
BS="${BLOCK_SIZE:-1048576}"
OUT="${STATE_DIRECTORY:-/tmp}/batch.out"
LOG="${LOGS_DIRECTORY:-/tmp}/batch.log"
if (( TOTAL % BS != 0 )); then
  echo "epoch=$(date +%s) status=config_error block_size=$BS (20971520의 약수여야 함)" >> "$LOG"; exit 1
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

# 정상 상태의 부하: 실습 1·2·4는 같은 목표 RPS를 쓰고, 장애에서는 요청의 구성만 바뀐다.
write_baseline_config() {
  mkdir -p "$ETC_DIR"; touch "$ETC_DIR/$MARK"
  cat > "$ETC_DIR/order-api.env" <<'EOF'
# 주문 API 실행 설정 (바꾼 뒤: systemctl restart se-ts-order-api)
WORKERS=4
PATTERN=fixed
# -X perf: perf에서 파이썬 함수 이름을 보이게 함 (Python 3.12 이상)
PYTHON_OPTS=-X perf
EOF
  cat > "$ETC_DIR/load.env" <<'EOF'
# 부하 설정 (실습 중에는 바꾸지 마세요)
LOAD_ARGS=--mode orders --rps 20 --bad-every 0
EOF
  cat > "$ETC_DIR/batch.env" <<'EOF'
# 배치 작업 설정 (바꾼 뒤: systemctl restart se-ts-batch)
# BLOCK_SIZE는 20971520(20 MiB)의 약수여야 합니다.
BLOCK_SIZE=1048576
EOF
}

remove_lab_dropins() {
  # 랩 서비스(se-ts-order-api)의 드롭인 중 랩이 만든 것과 set-property 가 만든 CPUQuota 파일만 지운다.
  # systemctl revert 는 쓰지 않는다 (그 서비스의 모든 드롭인을 지우기 때문).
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
      [[ -n $left ]] && c_ylw "  [lab] 직접 만든 드롭인이 남아 있어 그대로 두었습니다: $left"
    fi
  done
  return 0
}

allowed_unit() { local u; for u in "${UNITS[@]}"; do [[ $1 == "$UNIT_DIR/$u.service" ]] && return 0; done; return 1; }
allowed_log()  { local n; for n in "${LOGNAMES[@]}"; do [[ $1 == "$n" ]] && return 0; done; return 1; }

# shellcheck disable=SC2120  # setup 실패 trap 에서 keep-state 인자로 호출됨
cleanup_assets() {
  # manifest에 있는 것 중, 랩이 만들 수 있는 경로이고 랩 표시가 있는 것만 지운다.
  # $1 == keep-state 이면 설치 기록(STATE_DIR)은 남긴다 (setup 실패 시 복구 기록 보존)
  local keep="${1:-}" kind path u n
  [[ -f $STATE_DIR/manifest ]] || return 0
  for u in "${UNITS[@]}"; do systemctl stop "$u.service" >/dev/null 2>&1 || true; done
  remove_lab_dropins
  while read -r kind path; do
    case $kind in
      unit)
        if ! allowed_unit "$path" || [[ -L $path ]]; then c_ylw "  [lab] 기록과 맞지 않아 건너뜀: $kind $path"; continue; fi
        [[ -e $path ]] || continue
        if ! grep -q "$LAB_TAG" "$path"; then c_ylw "  [lab] 랩 표시가 없어 지우지 않음: $path"; continue; fi
        u=$(basename "$path")
        systemctl disable "$u" >/dev/null 2>&1 || true
        rm -f "$path"
        systemctl reset-failed "$u" >/dev/null 2>&1 || true ;;
      logname)
        n=$path
        if ! allowed_log "$n"; then c_ylw "  [lab] 기록과 맞지 않아 건너뜀: $kind $n"; continue; fi
        rm -rf "${LOG_ROOT:?}/private/$n" "${LIB_ROOT:?}/private/$n"
        [[ -L $LOG_ROOT/$n ]] && rm -f "$LOG_ROOT/$n"
        [[ -L $LIB_ROOT/$n ]] && rm -f "$LIB_ROOT/$n"
        [[ -d $LOG_ROOT/$n && ! -L $LOG_ROOT/$n ]] && rm -rf "${LOG_ROOT:?}/$n"
        [[ -d $LIB_ROOT/$n && ! -L $LIB_ROOT/$n ]] && rm -rf "${LIB_ROOT:?}/$n" ;;
      dir)
        case $path in "$APP_DIR"|"$ETC_DIR"|"$STATE_DIR") ;; *) c_ylw "  [lab] 기록과 맞지 않아 건너뜀: $kind $path"; continue ;; esac
        [[ $path == "$STATE_DIR" ]] && continue          # 설치 기록은 맨 마지막에 따로 처리
        [[ -L $path ]] && { c_ylw "  [lab] 심볼릭 링크라 지우지 않음: $path"; continue; }
        [[ -f $path/$MARK ]] && rm -rf "$path" ;;
      *) c_ylw "  [lab] 알 수 없는 기록: $kind $path" ;;
    esac
  done < <(tac "$STATE_DIR/manifest")
  systemctl daemon-reload
  if [[ $keep != keep-state && -f $STATE_DIR/$MARK && ! -L $STATE_DIR ]]; then rm -rf "$STATE_DIR"; fi
}

# 기준 환경 허용 범위: 집계 요청 1건 계산 시간(중앙값)이 BENCH_MAX초 이하이면
# 워커 4개로 초당 45건을 충분한 여유를 두고 처리한다 (Evidence v0.5 참조).
BENCH_MAX=0.045
cpu_bench() {
  python3 -X perf -c 'import time,statistics
t=[]
for _ in range(15):
    a=time.perf_counter(); sum(i*i for i in range(600000)); t.append(time.perf_counter()-a)
print(f"{statistics.median(t):.4f}")' 2>/dev/null || python3 -c 'import time;a=time.perf_counter();sum(i*i for i in range(600000));print(f"{time.perf_counter()-a:.4f}")'
}

bench_note() {   # 기준보다 느린 VM이면 안내
  local b; b=$(cat "$STATE_DIR/cpu_bench" 2>/dev/null || true)
  [[ -n $b ]] || return 0
  if awk -v b="$b" -v m="$BENCH_MAX" 'BEGIN{exit !(b>m)}'; then
    c_ylw "[lab] 이 VM의 집계 요청 1건 계산 시간은 ${b}초로 기준(${BENCH_MAX}초 이하)보다 느립니다. 실습 2·4는 정답 조치 뒤에도 부하 기준을 못 맞출 수 있습니다. 더 빠른 CPU의 VM을 쓰거나 vCPU를 늘리세요."
  fi
}

setup() {
  local u n
  need_root setup
  detect_os
  if installed; then info "이미 설치되어 있습니다."; return 0; fi
  n=$(nproc)
  if (( n < 4 )) && [[ ${SE_TS_ALLOW_SMALL:-} != 1 ]]; then
    die "vCPU가 ${n}개입니다. 실습 2·4는 vCPU 4개 기준이라 정답 조치 후에도 응답 기준을 못 맞출 수 있습니다. VM을 vCPU 4개로 늘린 뒤 다시 실행하세요. (그대로 진행: sudo SE_TS_ALLOW_SMALL=1 bash lab.sh setup)"
  fi
  [[ $OS_TARGET == yes ]] || c_ylw "[lab] 지원 대상 버전이 아닌 OS입니다(${OS_PRETTY}). 계속 진행합니다."
  preflight
  mkdir -p "$STATE_DIR"; touch "$STATE_DIR/$MARK"
  # 앞선 설치 시도의 기록(manifest·패키지 변경)은 지우지 않고 이어 쓴다
  [[ -f $STATE_DIR/manifest ]] || : > "$STATE_DIR/manifest"
  # 설치 도중 실패하면 지금까지 만든 랩 자산을 정리한다 (패키지는 그대로)
  # shellcheck disable=SC2154
  trap 'rc=$?; if [[ $rc -ne 0 ]]; then c_red "[lab] 설치 중 오류(코드 $rc). 만든 자산을 정리하고 기록은 $STATE_DIR 에 남깁니다."; cleanup_assets keep-state || true; echo "rc=$rc date=$(date -Is)" >> "$STATE_DIR/setup-failed"; c_ylw "[lab] 기록까지 지우려면: sudo bash $0 cleanup"; fi' EXIT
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
  c_grn "[lab] 설치 완료."
  cpu_bench > "$STATE_DIR/cpu_bench" || true
  info "집계 요청 1건 계산 시간(중앙값): $(cat "$STATE_DIR/cpu_bench")초 (기준 ${BENCH_MAX}초 이하)"
  bench_note
  info "이번 설치로 새로 설치되거나 버전이 바뀐 패키지 $(wc -l < "$STATE_DIR/pkgs.changed")개 (목록: $STATE_DIR/pkgs.changed)"
  info "cleanup은 패키지를 지우지 않습니다. VM을 완전히 되돌리려면 스냅샷을 복원하세요."
}

# ---------------------------------------------------------------- 시나리오
stop_all() {
  systemctl stop "${UNITS[@]/%/.service}" >/dev/null 2>&1 || true
  remove_lab_dropins   # 랩 드롭인과 set-property 가 만든 CPUQuota 파일만 제거 (revert 사용 안 함)
  systemctl daemon-reload
}

truncate_logs() {
  local f
  for f in "$API_LOG" "$LOAD_LOG" "$BATCH_LOG"; do [[ -f $f ]] && : > "$f"; done
  return 0
}

reset() {
  need_root reset
  installed || die "설치되어 있지 않습니다."
  assert_lab_owned
  stop_all
  write_baseline_config
  write_units
  truncate_logs
  rm -f "$STATE_DIR/current"
  c_grn "[lab] 정상 상태로 되돌렸습니다 (모든 실습 서비스 중지)."
}

start() {
  local n="${1:-}"
  [[ $n =~ ^[1-4]$ ]] || die "실습 번호(1~4)를 주세요: sudo bash $0 start 1"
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
      MSG="주문 화면이 느리다는 신고가 들어왔습니다. 상품 조회도, 주문 생성도 느립니다."
      ;;
    2)
      sed -i 's/^WORKERS=.*/WORKERS=1/' "$ETC_DIR/order-api.env"
      echo 'LOAD_ARGS=--mode report --rps 45' > "$ETC_DIR/load.env"
      systemctl start se-ts-order-api se-ts-load
      MSG="집계 API가 느리다는 신고가 들어왔습니다. 모니터링의 서버 CPU 사용률은 낮아 보입니다."
      ;;
    3)
      sed -i 's/^BLOCK_SIZE=.*/BLOCK_SIZE=1/' "$ETC_DIR/batch.env"
      systemctl start se-ts-order-api se-ts-load se-ts-batch
      MSG="배치 작업이 평소보다 훨씬 오래 걸린다는 연락이 왔습니다."
      ;;
    4)
      mkdir -p "$DROPIN_DIR"
      printf '# %s — 실습 4 장애 설정\n[Service]\nCPUQuota=50%%\n' "$LAB_TAG" > "$DROPIN_FILE"
      echo 'LOAD_ARGS=--mode report --rps 45' > "$ETC_DIR/load.env"
      systemctl daemon-reload
      systemctl start se-ts-order-api se-ts-load
      MSG="서비스가 느리다는 신고가 들어왔습니다. 서버 전체 CPU는 여유가 있어 보입니다."
      ;;
  esac
  echo "$n" > "$STATE_DIR/current"
  echo
  c_ylw "== 실습 $n 시작 =="
  echo "$MSG"
  echo "앱: $BASE_URL"
  echo "로그: $API_LOG  /  부하 결과: $LOAD_LOG$([[ $n == 3 ]] && echo "  /  배치: $BATCH_LOG")"
  echo "증거를 모으고 원인을 찾아 조치한 뒤:  sudo bash $0 check $n"
  echo "(증상이 충분히 나타나기까지 20~30초 기다리세요)"
}

# ---------------------------------------------------------------- 자가 확인
pass=0; fail=0
ok()   { c_grn "  [PASS] $*"; pass=$((pass+1)); }
ng()   { c_red "  [FAIL] $*"; fail=$((fail+1)); }
note() { c_ylw "  [참고] $*"; }
lt()   { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a<b)}'; }

quota_ok() {
  # systemd 표기(500ms, 4s, 1.500000s, infinity)가 1코어(1s) 이상이면 성공. 빈 값·알 수 없는 값은 실패
  local q="$1"
  [[ $q == infinity ]] && return 0
  [[ $q =~ ^[0-9]+(\.[0-9]+)?(us|ms|s)$ ]] || return 1
  awk -v q="$q" 'BEGIN{ v=q+0; if (q ~ /ms$/) v=v/1000; else if (q ~ /us$/) v=v/1000000; exit !(v>=1) }'
}

# N건 요청 중 "기대 상태 코드 + limit초 미만"인 건수와 가장 느린 시간
probe() {
  local method="$1" path="$2" expect="$3" limit="$4" n="${5:-10}" data="${6:-}" good=0 worst=0 out code t i
  for i in $(seq "$n"); do
    # 이미 기준(n-1건)을 넘을 수 없으면 일찍 멈춘다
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
  # check_probe 설명 METHOD PATH 기대코드 제한초 [데이터]
  local label="$1" r good worst
  r=$(probe "$2" "$3" "$4" "$5" 10 "${6:-}"); good=${r% *}; worst=${r#* }
  if [[ $good -ge 9 ]]; then ok "$label: 10건 중 ${good}건이 $4 응답·${5}초 미만 (가장 느린 ${worst}s)"
  else ng "$label: 기준(10건 중 9건 이상 $4 응답·${5}초 미만) 미달 — 정상 ${good}건, 가장 느린 ${worst}s(3s = 시간 초과)"; fi
}

main_pid() { systemctl show -p MainPID --value "$1" 2>/dev/null || echo 0; }
running_cmdline() { local p; p=$(main_pid "$1"); [[ $p -gt 0 ]] && tr '\0' ' ' < "/proc/$p/cmdline"; }

# 실습별 부하 설정(바뀌면 안 됨)
expected_load_args() {
  case $1 in
    1) echo "--mode orders --rps 20 --bad-every 10" ;;
    3) echo "--mode orders --rps 20 --bad-every 0" ;;
    2|4) echo "--mode report --rps 45" ;;
  esac
}

# 부하 기록 한 줄을 판정한다 (단위 시험을 위해 분리). 인자: 기록줄 거절기대비율(0~1)
# 출력: "OK 설명" 또는 "NG 설명"
# 기준 (vCPU 4 기준 환경에서 정한 허용 오차)
#  1) offered >= 목표×구간×0.9   : 부하 발생기가 목표 요청률을 실제로 냈다
#  2) sent    >= offered×0.98     : 대기 요청이 밀려 보내지 못한 건(skipped)이 2% 이하
#  3) 완료    >= sent×0.9         : 보낸 만큼 응답이 끝났다 (구간 경계 오차 허용)
#  4) error+timeout <= 완료×0.02
#  5) 정상 응답 비율: ok >= 완료×(1-기대거절-0.05), rejected <= 완료×(기대거절+0.05)
#  6) inflight <= 목표 1초 분량 : 응답 대기가 쌓이지 않았다
judge_load_line() {
  # 인자: 기록줄 거절기대비율(0~1) [시나리오 목표 초당 건수]
  awk -v line="$1" -v rexp="$2" -v want="${3:-}" 'BEGIN{
    n=split(line, f, " "); for(i=1;i<=n;i++){ split(f[i], kv, "="); v[kv[1]]=kv[2] }
    m=split("target_rps window_s offered sent ok rejected exp400 error timeout skipped inflight", req, " ")
    for (i=1;i<=m;i++) if (!(req[i] in v)) miss=1   # 값을 읽기 전에 검사 (awk는 읽으면 항목을 만든다)
    tr=v["target_rps"]+0; w=v["window_s"]+0; off=v["offered"]+0; se=v["sent"]+0; ok=v["ok"]+0
    rj=v["rejected"]+0; e4=v["exp400"]+0; er=v["error"]+0; to=v["timeout"]+0; sk=v["skipped"]+0; inf=v["inflight"]+0
    done=ok+rj+er+to
    msg=sprintf("목표 %g/초×%.0f초=%.0f건, 보내야 함 %d, 보냄 %d, 완료 %d(성공 %d, 거절 %d[의도한 400 %d], 오류 %d, 시간 초과 %d), 못 보냄 %d, 대기 %d", tr, w, tr*w, off, se, done, ok, rj, e4, er, to, sk, inf)
    why=""
    if (miss || tr<=0) why=why " 기록 형식 오류"
    else {
      if (want != "" && tr != want+0) why=why " 기록된 목표 요청률이 실습 기준(" want "/초)과 다름"
      if (w < 9 || w > 11) why=why " 관측 구간이 10초가 아님"
      if (off < tr*w*0.9) why=why " 목표 요청률 미달"
      if (se < off*0.98) why=why " 밀려서 못 보낸 요청 많음"
      if (done < se*0.9) why=why " 보낸 요청 대부분이 끝나지 않음"
      if (er+to > done*0.02) why=why " 오류·시간 초과 많음"
      if (ok < done*(1-rexp-0.05)) why=why " 정상 응답 비율 낮음"
      if (rj > done*(rexp+0.05)) why=why " 거절 비율 높음"
      if (rexp > 0 && e4 < done*(rexp-0.05)) why=why " 의도한 거절(400) 부족"
      if (rj-e4 > done*0.02) why=why " 예상 밖 4xx 많음"
      if (inf > tr) why=why " 응답 대기가 쌓임"
    }
    if (why=="") print "OK " msg; else print "NG " msg " →" why
  }'
}

check_load_health() {
  # 조치 뒤 새로 기록된 10초 구간 중 연속 2개가 모두 기준을 만족해야 PASS.
  # 조치 직후 밀려 있던 요청이 빠지는 동안(안정화)은 최대 LOAD_SETTLE_S초(기본 180초)까지 기다린다.
  local n="$1" want got rexp t0 lines r i a b ra rb deadline
  want=$(expected_load_args "$n")
  got=$(sed -n 's/^LOAD_ARGS=//p' "$ETC_DIR/load.env" 2>/dev/null | tail -1)
  if [[ $got != "$want" ]]; then ng "부하 설정이 바뀌었습니다 (기대: $want / 현재: ${got:-없음}). 요청을 줄이는 것은 해결이 아닙니다"; return; fi
  # 실제로 실행 중인 부하 발생기의 인자도 시나리오 값과 같아야 함 (파일만 되돌린 경우 탐지)
  local cmd wrps
  cmd=$(running_cmdline se-ts-load || true); cmd=" ${cmd% } "
  if [[ $cmd != *" $want "* ]]; then ng "실행 중인 부하 발생기 인자가 실습 기준과 다릅니다 (기대: $want / 실행 중: ${cmd:- 없음 }). 설정을 바꿨다면 되돌리고 se-ts-load 를 재시작하세요"; return; fi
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
  if [[ -z $b ]]; then ng "부하 발생기의 새 기록이 없습니다 (부하가 멈췄을 수 있음, $LOAD_LOG)"; return; fi
  i=0
  for r in "$ra" "$rb"; do
    i=$((i+1))
    if [[ $r == OK* ]]; then ok "부하 구간 $i 정상: ${r#OK }"; else ng "부하 구간 $i 이상: ${r#NG }"; fi
  done
}

cgroup_path() { echo "/sys/fs/cgroup$(systemctl show -p ControlGroup --value se-ts-order-api 2>/dev/null)"; }
cpu_stat() { awk -v k="$2" '$1==k{print $2}' "$1/cpu.stat" 2>/dev/null || true; }

check() {
  local n="${1:-}" cur
  [[ $n =~ ^[1-4]$ ]] || die "실습 번호(1~4)를 주세요: sudo bash $0 check 1"
  need_root check
  installed || die "설치되어 있지 않습니다. 먼저 sudo bash $0 start $n"
  cur=$(cat "$STATE_DIR/current" 2>/dev/null || true)
  [[ $cur == "$n" ]] || die "지금 진행 중인 실습은 '${cur:-없음}'입니다. 실습 $n 을 채점하려면 먼저 sudo bash $0 start $n"
  pass=0; fail=0
  echo "== 실습 $n 자가 확인 (약 40초~3분) =="
  systemctl is-active --quiet se-ts-order-api && ok "주문 API 서비스 동작 중" \
    || ng "주문 API 서비스가 멈춰 있습니다 (서비스를 멈추는 것은 해결이 아닙니다)"
  if grep -qx 'LOAD_ARGS=.*' "$ETC_DIR/load.env" && systemctl is-active --quiet se-ts-load; then
    ok "부하 발생기 동작 중"
  else ng "부하 발생기가 멈춰 있습니다 (요청을 끊는 것은 해결이 아닙니다)"; fi
  local cmd
  cmd=$(running_cmdline se-ts-order-api || true)
  case $n in
    1)
      if [[ $cmd == *"--pattern fixed"* ]]; then ok "실행 중인 API가 수정한 검증 로직(fixed)을 사용"
      elif [[ $cmd == *"--pattern none"* ]]; then ng "입력 검증을 끈 상태(none)입니다. 증상은 사라지지만 검증이 없어지는 위험한 조치입니다"
      else ng "실행 중인 API가 아직 문제 검증 로직을 쓰고 있습니다 (설정만 바꾸고 재시작하지 않았는지 확인)"; fi
      check_load_health "$n"
      check_probe "상품 조회" GET /api/v1/products 200 0.5
      check_probe "정상 주문 생성" POST /api/v1/orders 201 0.5 '{"delivery_memo":"문 앞에 놓아 주세요"}'
      check_probe "제휴몰 B 형식 입력의 처리 시간" POST /api/v1/orders 400 0.5 '{"delivery_memo":"부재시경비실에맡겨주세요항상감사합니다문앞에놓아주시#B1029"}'
      note "제휴몰 B 주문은 빠르게 400(거절)으로 응답합니다. CPU 문제는 해결됐지만, 이 주문을 받을지는 업무 정책 결정이 남아 있습니다."
      ;;
    2)
      local w
      w=$(pgrep -P "$(main_pid se-ts-order-api)" 2>/dev/null | wc -l || true)
      if [[ $w -ge 2 ]]; then ok "실행 중인 API 워커 프로세스 ${w}개"
      else ng "실행 중인 API 워커 프로세스 ${w}개 (설정만 바꾸고 재시작하지 않았는지 확인)"; fi
      check_load_health "$n"
      check_probe "집계 API" GET /api/v1/report 200 1.0
      check_probe "상품 조회" GET /api/v1/products 200 0.5
      ;;
    3)
      if systemctl is-active --quiet se-ts-batch; then ok "배치 작업 동작 중"
      else ng "배치 작업이 멈춰 있습니다 (작업을 끄는 것은 해결이 아닙니다)"; fi
      local t0 line rs bs by st
      t0=$(date +%s); line=""
      for _ in $(seq 20); do   # 확인을 시작한 뒤 새로 끝난 배치 1회를 기다림 (최대 20초)
        line=$(awk -v t="$t0" -F'[= ]' '$1=="epoch" && $2>t' "$BATCH_LOG" 2>/dev/null | tail -1 || true)
        [[ -n $line ]] && break; sleep 1
      done
      if [[ -z $line ]]; then ng "20초 안에 배치 1회가 끝나지 않았습니다 (아직 느리거나 멈춤)"
      else
        rs=$(sed -n 's/.*run_seconds=\([0-9.]*\).*/\1/p' <<< "$line")
        bs=$(sed -n 's/.*block_size=\([0-9]*\).*/\1/p' <<< "$line")
        by=$(sed -n 's/.*bytes=\([0-9]*\).*/\1/p' <<< "$line")
        st=$(sed -n 's/.*status=\([a-z_]*\).*/\1/p' <<< "$line")
        if [[ $st == ok && $by == 20971520 ]]; then ok "배치 1회 정상 완료 (20,971,520 바이트)"
        else ng "배치 결과가 정상이 아닙니다 (status=${st:-?}, bytes=${by:-?})"; fi
        if lt "$rs" 1; then ok "배치 1회 ${rs}초 (기준 1초 미만, block_size=${bs})"
        else ng "배치 1회 ${rs}초 — 아직 느립니다 (block_size=${bs})"; fi
      fi
      check_load_health "$n"
      check_probe "상품 조회" GET /api/v1/products 200 0.5
      check_probe "정상 주문 생성" POST /api/v1/orders 201 0.5 '{"delivery_memo":"문 앞에 놓아 주세요"}'
      ;;
    4)
      local q cg p1 t1 p2 t2 dp dt
      q=$(systemctl show se-ts-order-api -p CPUQuotaPerSecUSec --value 2>/dev/null || true)
      if quota_ok "$q"; then ok "CPU 할당량 ${q} (1코어 이상)"
      else ng "CPU 할당량이 '${q:-확인 불가}' 입니다 (1코어 미만이거나 값을 읽지 못함)"; fi
      cg=$(cgroup_path)
      local mx
      mx=$(cat "$cg/cpu.max" 2>/dev/null || true)
      if [[ $mx == max* ]] || awk -v m="$mx" 'BEGIN{split(m,a," "); exit !(a[2]>0 && a[1]/a[2]>=1)}'; then
        ok "cgroup 실효 할당량 cpu.max='${mx}' (1코어 이상 또는 제한 없음)"
      else ng "cgroup 실효 할당량 cpu.max='${mx:-읽지 못함}' — 실제 적용된 제한이 아직 1코어 미만입니다 (재시작·daemon-reload 확인)"; fi
      p1=$(cpu_stat "$cg" nr_periods); t1=$(cpu_stat "$cg" nr_throttled)
      sleep 5
      p2=$(cpu_stat "$cg" nr_periods); t2=$(cpu_stat "$cg" nr_throttled)
      if [[ -n $p1 && -n $p2 && -n $t1 && -n $t2 ]]; then
        dp=$((p2 - p1)); dt=$((t2 - t1))
        if [[ $dp -eq 0 ]] || (( dt * 10 < dp )); then ok "최근 5초 throttling ${dt}회 / 구간 ${dp}개 (10% 미만)"
        else ng "최근 5초 throttling ${dt}회 / 구간 ${dp}개 — 아직 할당량에 막히고 있습니다"; fi
      elif [[ -r $cg/cpu.max ]] && [[ $(cut -d' ' -f1 "$cg/cpu.max") == max ]]; then
        ok "cgroup cpu.max 제한 없음"
      else ng "cgroup cpu.stat 을 읽지 못했습니다 ($cg)"; fi
      check_load_health "$n"
      check_probe "집계 API" GET /api/v1/report 200 1.0
      ;;
  esac
  echo "실습 $n $(date -Is) pass=$pass fail=$fail" >> "$STATE_DIR/results"
  echo
  if [[ $fail -eq 0 ]]; then
    success_banner "$n"
    echo "  ($pass 항목 통과) 해설 답안지와 비교해 원인 설명도 채점해 보세요. 다음 실습 전: sudo bash $0 reset"
    local done_all=1 k
    for k in 1 2 3 4; do grep -q "^실습 $k .* fail=0$" "$STATE_DIR/results" || done_all=0; done
    [[ $done_all -eq 1 ]] && c_grn "  실습 1~4를 모두 해결했습니다. 정리: sudo bash $0 cleanup, 그다음 VM 스냅샷 복원"
    return 0
  fi
  c_red "결과: 아직 해결되지 않음 (실패 $fail 항목)."
  if [[ $n == 2 || $n == 4 ]]; then
    echo "  참고: 서비스를 재시작하지 않고 설정만 바꾼 직후라면 밀린 요청이 남아 있을 수 있습니다. 1~2분 뒤 다시 check 해 보세요 (check는 이미 최대 3분 기다렸습니다)."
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
  c_grn "  Success!!  실습 $n 해결 — 조치가 정답과 같습니다."
}

status() {
  local u
  detect_os
  echo "OS: $OS_PRETTY (family=$OS_FAMILY, 지원 대상 버전=$OS_TARGET — 인수시험 상태는 Evidence 참조)"
  if installed; then echo "설치: $(cat "$STATE_DIR/installed")"; else echo "설치: 안 됨"; fi
  echo "진행 중 실습: $(cat "$STATE_DIR/current" 2>/dev/null || echo 없음)"
  echo "집계 요청 1건 계산 시간: $(cat "$STATE_DIR/cpu_bench" 2>/dev/null || echo 미측정)초 (기준 ${BENCH_MAX}초 이하)"
  for u in "${UNITS[@]}"; do printf '  %-18s %s\n' "$u" "$(systemctl is-active "$u" 2>/dev/null || true)"; done
}

cleanup() {
  need_root cleanup
  detect_os
  local yes="${1:-}"
  if ! installed; then
    if [[ -f $STATE_DIR/manifest && -f $STATE_DIR/$MARK ]]; then
      c_ylw "[lab] 설치가 끝나지 않은 흔적이 있습니다. 기록된 자산만 정리합니다."
    else
      die "이 랩이 설치한 기록이 없습니다. 지울 것이 없습니다."
    fi
  fi
  echo "이 랩이 만든 다음 자산만 지웁니다 (설치 기록: $STATE_DIR/manifest):"
  sed 's/^/  - /' "$STATE_DIR/manifest"
  echo "지우지 않는 것: 설치·업그레이드된 패키지 (목록은 $PKG_REC_DIR/se-ts-lab-pkgs.changed.<시각>.txt 로 남김), 직접 만든 드롭인 설정"
  echo "VM을 실습 전 상태로 완전히 되돌리려면 정리 후 VM 스냅샷을 복원하세요."
  if [[ $yes != "-y" ]]; then
    read -r -p "계속할까요? [y/N] " ans
    [[ $ans == y || $ans == Y ]] || { echo "취소했습니다."; exit 0; }
  fi
  local rec
  if [[ -s $STATE_DIR/pkgs.changed ]]; then
    rec="$PKG_REC_DIR/se-ts-lab-pkgs.changed.$(date +%Y%m%d-%H%M%S).txt"
    [[ -e $rec ]] && rec="${rec%.txt}.$$.txt"          # 기존 기록을 덮어쓰지 않음
    cp "$STATE_DIR/pkgs.changed" "$rec" && info "패키지 변경 목록을 $rec 로 남겼습니다."
  fi
  cleanup_assets
  c_grn "[lab] 랩 자산 정리 완료. 패키지는 그대로 두었습니다."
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
