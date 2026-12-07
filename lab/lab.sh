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
# 버전   : v0.3 (2026-12-07) — Rocky Linux·Ubuntu VM 전체 실행 검증 전
# =============================================================================
set -euo pipefail

LAB_VERSION="0.3"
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
PORT=8080
BASE_URL="http://127.0.0.1:${PORT}"
DROPIN_DIR="$UNIT_DIR/se-ts-order-api.service.d"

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
    rocky:10*|ubuntu:26.04*) OS_VERIFIED=yes ;;
    *) OS_VERIFIED=no ;;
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

preflight() {
  # 이미 있는 것을 덮어쓰지 않는다: 랩 표시가 없는 같은 이름의 자산이 있으면 중단
  local p u n bad=0
  for p in "$APP_DIR" "$ETC_DIR" "$STATE_DIR"; do
    if [[ -e $p && ! -f $p/$MARK ]]; then c_red "  이미 있는 경로: $p (이 랩이 만든 것이 아님)"; bad=1; fi
  done
  for u in "${UNITS[@]}"; do
    if [[ -e $UNIT_DIR/$u.service ]] && ! grep -q "SE-TS-001 lab" "$UNIT_DIR/$u.service" 2>/dev/null; then
      c_red "  이미 있는 서비스: $u.service"; bad=1
    fi
    if [[ ! -e $UNIT_DIR/$u.service ]] && systemctl cat "$u.service" >/dev/null 2>&1; then
      c_red "  같은 이름의 서비스가 다른 위치에 있음: $u.service"; bad=1
    fi
  done
  for n in "${LOGNAMES[@]}"; do
    if [[ -e /var/log/$n || -e /var/log/private/$n ]] && [[ ! -f $STATE_DIR/manifest ]]; then
      c_red "  이미 있는 로그 경로: /var/log/$n"; bad=1
    fi
  done
  if port_in_use && ! systemctl is-active --quiet se-ts-order-api 2>/dev/null; then
    c_red "  127.0.0.1:$PORT 를 다른 프로그램이 쓰고 있습니다"; bad=1
  fi
  [[ $bad -eq 0 ]] || die "충돌이 있어 설치하지 않았습니다. 실습 전용 VM에서 실행하세요."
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
- 목표 RPS로 요청을 보내고 10초마다 실제 결과를 $LOGS_DIRECTORY/load.log 에 남긴다.
  형식: epoch=초 sent=보낸건수 ok=2xx건수 rejected=4xx건수 error=5xx·연결실패 timeout=시간초과
        skipped=앞선 요청이 밀려 보내지 못한 건수 avg_s=평균응답
"""
import argparse, json, os, sys, threading, time, urllib.error, urllib.request

GOOD_MEMO = "문 앞에 놓아 주세요"
BAD_MEMO = "부재시경비실에맡겨주세요항상감사합니다문앞에놓아주시#B1029"
MODE = "orders"
LOCK = threading.Lock()
ST = dict(sent=0, ok=0, rejected=0, error=0, timeout=0, skipped=0, t=0.0)
MAX_INFLIGHT = 150   # 동시에 기다리는 요청 상한. 넘으면 보내지 않고 skipped로 센다


def bump(k, dt):
    with LOCK:
        ST[k] += 1
        ST["t"] += dt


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
        bump("rejected" if e.code < 500 else "error", time.time() - t0)
    except TimeoutError:
        bump("timeout", time.time() - t0)
    except Exception as e:
        bump("timeout" if "timed out" in str(e) else "error", time.time() - t0)


def reporter(out):
    while True:
        time.sleep(10)
        with LOCK:
            s = dict(ST)
            for k in ST:
                ST[k] = 0 if k != "t" else 0.0
        done = s["ok"] + s["rejected"] + s["error"] + s["timeout"]
        avg = s["t"] / done if done else 0
        out.write(f"epoch={int(time.time())} sent={s['sent']} ok={s['ok']} rejected={s['rejected']} "
                  f"error={s['error']} timeout={s['timeout']} skipped={s['skipped']} avg_s={avg:.3f}\n")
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
    d = os.environ.get("LOGS_DIRECTORY")
    out = open(os.path.join(d.split(":")[0], "load.log"), "a") if d else sys.stdout
    threading.Thread(target=reporter, args=(out,), daemon=True).start()
    end = time.time() + a.seconds if a.seconds else None
    i = 0
    while end is None or time.time() < end:
        i += 1
        bad = a.bad_every > 0 and i % a.bad_every == 0
        if threading.active_count() < MAX_INFLIGHT:
            with LOCK:
                ST["sent"] += 1
            threading.Thread(target=req, args=(a.url, bad, i), daemon=True).start()
        else:
            with LOCK:
                ST["skipped"] += 1
        time.sleep(1 / a.rps)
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

cleanup_assets() {
  # manifest에 있는 것만 지운다
  local kind path u n
  [[ -f $STATE_DIR/manifest ]] || return 0
  for u in "${UNITS[@]}"; do systemctl stop "$u.service" >/dev/null 2>&1 || true; done
  while read -r kind path; do
    case $kind in
      unit)
        u=$(basename "$path")
        systemctl disable "$u" >/dev/null 2>&1 || true
        systemctl revert "$u" >/dev/null 2>&1 || true
        rm -f "$path"; rm -rf "$path.d"
        systemctl reset-failed "$u" >/dev/null 2>&1 || true ;;
      logname)
        n=$path
        rm -rf "/var/log/private/$n" "/var/lib/private/$n"
        [[ -L /var/log/$n ]] && rm -f "/var/log/$n"
        [[ -L /var/lib/$n ]] && rm -f "/var/lib/$n"
        [[ -d /var/log/$n && ! -L /var/log/$n ]] && rm -rf "/var/log/$n"
        [[ -d /var/lib/$n && ! -L /var/lib/$n ]] && rm -rf "/var/lib/$n" ;;
      dir)
        [[ -f $path/$MARK ]] && rm -rf "$path" ;;
    esac
  done < <(tac "$STATE_DIR/manifest")
  systemctl daemon-reload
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
  [[ $OS_VERIFIED == yes ]] || c_ylw "[lab] 검증 대상이 아닌 OS입니다(${OS_PRETTY}). 계속 진행합니다."
  preflight
  mkdir -p "$STATE_DIR"; touch "$STATE_DIR/$MARK"
  : > "$STATE_DIR/manifest"
  # 설치 도중 실패하면 지금까지 만든 랩 자산을 정리한다 (패키지는 그대로)
  # shellcheck disable=SC2154
  trap 'rc=$?; if [[ $rc -ne 0 ]]; then c_red "[lab] 설치 중 오류(코드 $rc). 만든 자산을 정리합니다."; cleanup_assets || true; rm -rf "$STATE_DIR"; fi' EXIT
  manifest_add dir "$STATE_DIR"
  pkg_snapshot > "$STATE_DIR/pkgs.before"
  install_packages
  pkg_snapshot > "$STATE_DIR/pkgs.after"
  comm -13 "$STATE_DIR/pkgs.before" "$STATE_DIR/pkgs.after" > "$STATE_DIR/pkgs.changed" || true
  manifest_add dir "$APP_DIR"; write_app
  manifest_add dir "$ETC_DIR"; write_baseline_config
  for u in "${UNITS[@]}"; do manifest_add unit "$UNIT_DIR/$u.service"; done
  for n in "${LOGNAMES[@]}"; do manifest_add logname "$n"; done
  write_units
  trap - EXIT
  echo "version=$LAB_VERSION os=$OS_FAMILY date=$(date -Is)" > "$STATE_DIR/installed"
  c_grn "[lab] 설치 완료."
  info "이번 설치로 새로 설치되거나 버전이 바뀐 패키지 $(wc -l < "$STATE_DIR/pkgs.changed")개 (목록: $STATE_DIR/pkgs.changed)"
  info "cleanup은 패키지를 지우지 않습니다. VM을 완전히 되돌리려면 스냅샷을 복원하세요."
}

# ---------------------------------------------------------------- 시나리오
stop_all() {
  systemctl stop "${UNITS[@]/%/.service}" >/dev/null 2>&1 || true
  systemctl revert se-ts-order-api.service >/dev/null 2>&1 || true   # set-property 등 런타임·드롭인 설정 제거
  rm -rf "$DROPIN_DIR"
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
      printf '[Service]\nCPUQuota=50%%\n' > "$DROPIN_DIR/40-limits.conf"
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

check_load_health() {
  # 부하 발생기가 실제로 요청을 보내고 있고, 최근 10초 결과에서 오류·시간 초과가 5% 미만인지
  local line sent okc rej err to sk epoch now
  now=$(date +%s)
  sleep 11   # 조치 뒤 새 집계가 한 번 이상 나오도록 기다림
  line=$(tail -1 "$LOAD_LOG" 2>/dev/null || true)
  if [[ -z $line ]]; then ng "부하 발생기 결과 기록이 없습니다 ($LOAD_LOG)"; return; fi
  epoch=$(sed -n 's/.*epoch=\([0-9]*\).*/\1/p' <<< "$line")
  sent=$(sed -n 's/.*sent=\([0-9]*\).*/\1/p' <<< "$line")
  okc=$(sed -n 's/.* ok=\([0-9]*\).*/\1/p' <<< "$line")
  rej=$(sed -n 's/.*rejected=\([0-9]*\).*/\1/p' <<< "$line")
  err=$(sed -n 's/.*error=\([0-9]*\).*/\1/p' <<< "$line")
  to=$(sed -n 's/.*timeout=\([0-9]*\).*/\1/p' <<< "$line")
  sk=$(sed -n 's/.*skipped=\([0-9]*\).*/\1/p' <<< "$line"); sk=${sk:-0}
  if [[ -z $epoch || $epoch -lt $now ]]; then ng "부하 발생기의 최근 기록이 없습니다 (부하가 멈췄을 수 있음)"; return; fi
  local tot=$((okc + rej + err + to))
  if [[ $sent -gt 0 && $tot -gt 0 ]] && (( (err + to + sk) * 20 < tot + sk )); then
    ok "부하 정상 처리: 최근 10초 보냄 ${sent}, 성공 ${okc}, 거절(4xx) ${rej}, 오류 ${err}, 시간 초과 ${to}, 밀려서 못 보냄 ${sk}"
  else
    ng "부하 처리 이상: 최근 10초 보냄 ${sent}, 성공 ${okc}, 거절(4xx) ${rej}, 오류 ${err}, 시간 초과 ${to}, 밀려서 못 보냄 ${sk}"
  fi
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
  echo "== 실습 $n 자가 확인 (약 30초) =="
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
      check_load_health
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
      check_load_health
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
      check_load_health
      ;;
    4)
      local q cg p1 t1 p2 t2 dp dt
      q=$(systemctl show se-ts-order-api -p CPUQuotaPerSecUSec --value 2>/dev/null || true)
      if quota_ok "$q"; then ok "CPU 할당량 ${q} (1코어 이상)"
      else ng "CPU 할당량이 '${q:-확인 불가}' 입니다 (1코어 미만이거나 값을 읽지 못함)"; fi
      cg=$(cgroup_path)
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
      check_load_health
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
  echo "OS: $OS_PRETTY (family=$OS_FAMILY, 검증 대상=$OS_VERIFIED)"
  if installed; then echo "설치: $(cat "$STATE_DIR/installed")"; else echo "설치: 안 됨"; fi
  echo "진행 중 실습: $(cat "$STATE_DIR/current" 2>/dev/null || echo 없음)"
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
  echo "지우지 않는 것: 설치·업그레이드된 패키지 (목록: $STATE_DIR/pkgs.changed — 정리 전에 복사해 두세요)"
  echo "VM을 실습 전 상태로 완전히 되돌리려면 정리 후 VM 스냅샷을 복원하세요."
  if [[ $yes != "-y" ]]; then
    read -r -p "계속할까요? [y/N] " ans
    [[ $ans == y || $ans == Y ]] || { echo "취소했습니다."; exit 0; }
  fi
  [[ -s $STATE_DIR/pkgs.changed ]] && cp "$STATE_DIR/pkgs.changed" "/root/se-ts-lab-pkgs.changed.txt" 2>/dev/null \
    && info "패키지 변경 목록을 /root/se-ts-lab-pkgs.changed.txt 로 남겼습니다."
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
