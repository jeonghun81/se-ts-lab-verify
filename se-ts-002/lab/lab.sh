#!/usr/bin/env bash
# =============================================================================
# SE-TS-002 실습 랩 — "메모리 부족으로 프로세스가 OOM으로 반복 재시작된다"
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
#          앱은 127.0.0.1:8082 에만 열리며 방화벽 설정은 바꾸지 않습니다.
# 버전   : v0.1 (2026-12-08) — 기준 환경 Rocky Linux 10.3, vCPU 4, 메모리 4GB. 인수시험 결과는 Evidence 참조
#          Ubuntu 26.04는 추가 지원 검증 대상
# =============================================================================
set -euo pipefail

LAB_ID="SE-TS-002"
LAB_VERSION="0.1"
APP_DIR=/opt/se-ts-lab-002
ETC_DIR=/etc/se-ts-lab-002
STATE_DIR=/var/lib/se-ts-lab-002
UNIT_DIR=/etc/systemd/system
SLICE=se_ts_002.slice
UNITS=(se-ts-002-api se-ts-002-load se-ts-002-batch se-ts-002-guard se-ts-002-backup)
# 서비스별 로그(/var/log/이름)·상태(/var/lib/이름) 디렉터리 이름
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
SLICE_MAX_BYTES=1073741824          # se_ts_002.slice MemoryMax=1G (실습에서 '서버 메모리' 역할)
API_MAX_DEFAULT=256M
LOAD_ARGS_STD="--rps 20 --report-every 300"
MIN_MEM_KB=3400000                  # 4GB VM(커널이 보이는 값 약 3.6~3.8GiB) 기준 하한
# systemctl set-property 가 만드는 드롭인 (런타임 / 영구)
CTRL_DIRS=(/run/systemd/system.control /etc/systemd/system.control)
# set-property 를 받을 수 있는 랩 유닛
PROP_UNITS=(se-ts-002-api.service se-ts-002-batch.service "$SLICE")
# 유닛 파일이 놓일 수 있는 위치 (이 중 어디에든 같은 이름이 있으면 충돌)
UNIT_PATHS=(/etc/systemd/system /run/systemd/system /etc/systemd/system.control /run/systemd/system.control /run/systemd/transient /usr/lib/systemd/system /lib/systemd/system /usr/local/lib/systemd/system)

c_red() { printf '\033[31m%s\033[0m\n' "$*"; }
c_grn() { printf '\033[32m%s\033[0m\n' "$*"; }
c_ylw() { printf '\033[33m%s\033[0m\n' "$*"; }
info()  { printf '[lab] %s\n' "$*"; }
die()   { c_red "[lab] $*"; exit 2; }

need_root() { [[ $EUID -eq 0 ]] || die "root 권한이 필요합니다: sudo bash $0 $*"; }
installed() { [[ -f $STATE_DIR/installed && -f $STATE_DIR/$MARK ]]; }
all_unit_files() { local u; for u in "${UNITS[@]}"; do echo "$u.service"; done; echo "$SLICE"; }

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
manifest_add() { mkdir -p "$STATE_DIR"; echo "$1 $2" >> "$STATE_DIR/manifest"; }
manifest_once() { grep -qx "$1 $2" "$STATE_DIR/manifest" 2>/dev/null || manifest_add "$1" "$2"; }

port_in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; }
exists() { [[ -e $1 || -L $1 ]]; }   # 끊어진 심볼릭 링크도 "있음"으로 본다

# 랩이 만든 파일인지: 심볼릭 링크가 아닌 일반 파일이고 랩 표시가 있어야 함
lab_owned_file() { [[ -f $1 && ! -L $1 ]] && grep -q "$LAB_TAG" "$1" 2>/dev/null; }
# systemctl set-property 가 랩 유닛에 만든 파일인지: 일반 파일, set-property 머리말, 메모리·CPU 설정 외 없음
setprop_file() {
  [[ -f $1 && ! -L $1 ]] || return 1
  grep -q 'set-property' "$1" 2>/dev/null || return 1
  ! grep -vE '^[[:space:]]*(#.*)?$|^\[(Service|Slice)\]$|^(Memory[A-Za-z]*|CPUQuota|CPUWeight|TasksMax)=' "$1" | grep -q .
}

# 메모리 사용량·한도 판정 (단위 시험을 위해 분리) ------------------------------
# systemd 표기(256M, 1G, 268435456, infinity)나 cgroup 표기(max)를 바이트로. 알 수 없으면 빈 값
to_bytes() {
  awk -v v="$1" 'BEGIN{
    if (v=="infinity" || v=="max") { print "max"; exit }
    if (v !~ /^[0-9]+(\.[0-9]+)?[KMGT]?$/) exit
    n=v+0; u=substr(v, length(v), 1)
    if (u=="K") n*=1024; else if (u=="M") n*=1048576; else if (u=="G") n*=1073741824; else if (u=="T") n*=1099511627776
    printf "%.0f\n", n }'
}
# 한도가 '제한 없음'이 아닌 유한한 값인지
finite_limit() { local b; b=$(to_bytes "$1"); [[ -n $b && $b != max && $b -gt 0 ]]; }

# 10초 간격 anon 바이트 표본(공백 구분)에서 최근 연속 두 30초 구간의 증가량이 모두 limit_mb 미만이면 OK
# 출력: "OK 설명" / "NG 설명" / "WAIT 설명"(표본 부족)
judge_growth() {
  awk -v s="$1" -v lim="${2:-6}" 'BEGIN{
    n=split(s, a, " ")
    if (n < 7) { printf "WAIT 표본 %d개(7개 필요)\n", n; exit }
    g1=(a[n-3]-a[n-6])/1048576; g2=(a[n]-a[n-3])/1048576
    rate=(a[n]-a[1])/1048576/((n-1)*10)
    msg=sprintf("최근 30초 증가 %.1fMB, 그 앞 30초 %.1fMB (전체 평균 %.2fMB/초, 기준 30초 %gMB 미만)", g2, g1, rate, lim)
    if (g1 < lim && g2 < lim) print "OK " msg; else print "NG " msg }'
}

# 배치 기록 한 줄(event=end) 판정: status=ok, 처리량 export_mb 유지, 최대 메모리 peak_mb ≤ 상한
judge_batch_line() {
  awk -v line="$1" -v want_mb="${2:-960}" -v max_peak="${3:-256}" 'BEGIN{
    n=split(line, f, " "); for(i=1;i<=n;i++){ split(f[i], kv, "="); v[kv[1]]=kv[2] }
    if (!("event" in v) || v["event"]!="end" || !("peak_mb" in v) || !("status" in v) || !("export_mb" in v)) { print "NG 배치 기록 형식 오류"; exit }
    msg=sprintf("mode=%s 처리 %sMB, 한 번에 올린 최대 %sMB, %s초, status=%s", v["mode"], v["export_mb"], v["peak_mb"], v["run_seconds"], v["status"])
    why=""
    if (v["status"]!="ok") why=why " 정상 종료 아님"
    if (v["export_mb"]+0 != want_mb+0) why=why " 처리량이 실습 기준(" want_mb "MB)과 다름"
    if (v["peak_mb"]+0 > max_peak+0) why=why " 한 번에 올리는 양이 큼(" max_peak "MB 초과)"
    if (why=="") print "OK " msg; else print "NG " msg " →" why }'
}

# 감시 도구 기록에서 since 이후 재시작 횟수와 최대 사용률
guard_summary() {
  awk -v t="$2" -F'[= ]' '$1=="epoch" && $2>t { for(i=1;i<=NF;i++){ if($i=="used_pct" && $(i+1)>m) m=$(i+1); if($i=="action" && $(i+1)=="restart") r++ } }
    END{ printf "%d %.1f\n", r+0, m+0 }' "$1" 2>/dev/null || echo "0 0.0"
}

# ---------------------------------------------------------------- 소유 확인
lab_paths_report() {   # 랩 경로 중 랩 소유가 아닌 것을 출력 (없으면 출력 없음)
  local p f d
  for p in "$APP_DIR" "$ETC_DIR" "$STATE_DIR"; do
    if [[ -L $p ]] || { exists "$p" && [[ ! -f $p/$MARK ]]; }; then echo "랩 소유가 아닌 경로: $p"; fi
  done
  while read -r f; do
    if exists "$UNIT_DIR/$f" && ! lab_owned_file "$UNIT_DIR/$f"; then echo "랩 소유가 아닌 유닛 파일: $UNIT_DIR/$f"; fi
  done < <(all_unit_files)
  for d in "$API_DROPIN_DIR" "$BATCH_DROPIN_DIR"; do
    if [[ -L $d ]] || { exists "$d" && [[ ! -d $d ]]; }; then echo "드롭인 디렉터리가 일반 디렉터리가 아님: $d"; fi
  done
  for f in "$API_DROPIN" "$BATCH_DROPIN"; do
    if exists "$f" && ! lab_owned_file "$f"; then echo "랩 표시가 없거나 링크인 드롭인: $f"; fi
  done
}

# start·reset 전에: 랩이 쓰는 경로가 여전히 랩 소유인지 확인. 아니면 아무것도 바꾸지 않고 중단
assert_lab_owned() {
  local r
  r=$(lab_paths_report)
  [[ -z $r ]] || { while read -r l; do c_red "  $l"; done <<< "$r"; die "랩이 만들지 않은 파일이 랩 경로에 있어 아무것도 바꾸지 않았습니다. 위 파일을 확인하세요."; }
}

preflight() {
  # 이미 있는 것을 덮어쓰거나 지우지 않는다. 랩이 만든 것이 아닌 같은 이름의 자산이 하나라도 있으면 중단
  local p f d n bad=0 extra
  for p in "$APP_DIR" "$ETC_DIR" "$STATE_DIR"; do
    if [[ -L $p ]]; then c_red "  심볼릭 링크로 된 경로: $p"; bad=1
    elif exists "$p" && [[ ! -f $p/$MARK ]]; then c_red "  이미 있는 경로: $p (이 랩이 만든 것이 아님)"; bad=1; fi
  done
  while read -r f; do
    for d in "${UNIT_PATHS[@]}"; do
      if exists "$d/$f"; then
        if [[ $d == "$UNIT_DIR" ]] && lab_owned_file "$d/$f"; then :
        else c_red "  이미 있는 유닛 파일: $d/$f"; bad=1; fi
      fi
      if exists "$d/$f.d"; then
        # 랩 드롭인만 들어 있는 랩 드롭인 디렉터리가 아니면 충돌
        extra=1
        if [[ $d == "$UNIT_DIR" && -d $d/$f.d && ! -L $d/$f.d ]]; then
          case "$f" in
            se-ts-002-api.service)   [[ -z $(find "$d/$f.d" -mindepth 1 ! -path "$API_DROPIN" 2>/dev/null) ]] && { ! exists "$API_DROPIN" || lab_owned_file "$API_DROPIN"; } && extra=0 ;;
            se-ts-002-batch.service) [[ -z $(find "$d/$f.d" -mindepth 1 ! -path "$BATCH_DROPIN" 2>/dev/null) ]] && { ! exists "$BATCH_DROPIN" || lab_owned_file "$BATCH_DROPIN"; } && extra=0 ;;
          esac
        fi
        [[ $extra -eq 0 ]] || { c_red "  이미 있는 드롭인 설정: $d/$f.d"; bad=1; }
      fi
    done
    if systemctl cat "$f" >/dev/null 2>&1 && ! exists "$UNIT_DIR/$f"; then
      c_red "  같은 이름의 유닛이 다른 위치에 있음: $f"; bad=1
    fi
  done < <(all_unit_files)
  for n in "${LOGNAMES[@]}"; do
    for p in "$LOG_ROOT/$n" "$LIB_ROOT/$n" "$LOG_ROOT/private/$n" "$LIB_ROOT/private/$n"; do
      if exists "$p" && ! grep -qx "logname $n" "$STATE_DIR/manifest" 2>/dev/null; then
        c_red "  이미 있는 로그·상태 경로: $p"; bad=1
      fi
    done
  done
  if port_in_use && ! systemctl is-active --quiet se-ts-002-api 2>/dev/null; then
    c_red "  127.0.0.1:$PORT 를 다른 프로그램이 쓰고 있습니다"; bad=1
  fi
  [[ $bad -eq 0 ]] || die "충돌이 있어 설치하지 않았습니다. 아무것도 바꾸지 않았습니다. 실습 전용 VM에서 실행하세요."
}

# ---------------------------------------------------------------- 설치
install_packages() {
  info "패키지 설치 (${OS_PRETTY})"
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
"""SE-TS-002 실습용 주문 API (교육용, 운영 사용 금지)
- 프로세스 하나 안에서 스레드로 요청을 처리한다 (ThreadingHTTPServer).
- GET  /api/v1/products?id=N&rid=R : 상품 조회. 응답 캐시를 쓴다 (항목당 약 100KB)
    --cache-key product : 상품 번호로 캐시 (상품 50개 → 캐시 50개)
    --cache-key url     : 요청 주소 전체로 캐시 (rid가 매번 달라 항목이 계속 늘어남)
    --cache-max N       : 캐시 항목 상한. 0이면 상한 없음. 넘으면 가장 오래된 항목부터 버림
- GET  /api/v1/report   : 매출 집계. 처리하는 동안 약 64MB를 잠깐 쓴다
- POST /api/v1/orders   : 주문 생성
- --catalog v1|v2       : 시작할 때 상품 카탈로그를 메모리에 올림 (v1 약 60MB, v2 약 200MB)
- 접근 로그: $LOGS_DIRECTORY/access.log
  형식: 시각 메서드 경로 상태 처리시간(초) 캐시항목수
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
    # 실제로 메모리를 쓰도록 모든 바이트를 채운 객체를 만든다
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
    catalog = filled(CATALOG_MB[a.catalog] * MB)   # 상품 카탈로그를 메모리에 올림
    LOG.write(f"# start pid={os.getpid()} catalog={a.catalog}({len(catalog) // MB}MB) "
              f"cache_key={a.cache_key} cache_max={a.cache_max}\n")
    LOG.flush()
    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer.request_queue_size = 128
    ThreadingHTTPServer((a.host, a.port), H).serve_forever()
PYEOF
  cat > "$APP_DIR/load_lab.py" <<'PYEOF'
# -*- coding: utf-8 -*-
"""SE-TS-002 실습용 부하 발생기 (교육용)
- 목표 RPS(초당 요청 수)에 맞춰 요청을 보내고, 10초마다 그 구간의 결과를 $LOGS_DIRECTORY/load.log 에 남긴다.
  요청 구성: 상품 조회(id 1~50, 요청마다 다른 rid) 2/3, 주문 생성 1/3, 그리고 N건마다 매출 집계 1건
  형식: epoch=초 window_s=구간길이 target_rps=목표 offered=보내야 했던 건수(=sent+skipped)
        sent=실제로 보낸 건수 ok=2xx rejected=4xx exp400=0(이 랩에는 의도한 거절 없음) error=5xx·연결실패 timeout=시간초과
        skipped=대기 중 요청이 상한(150)을 넘어 보내지 못한 건수 inflight=기록 시점에 응답을 기다리는 건수
        avg_s=완료된 요청의 평균 응답 시간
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
"""SE-TS-002 실습용 정산 내보내기 배치 (교육용)
- 매 회차 EXPORT_MB 만큼의 데이터를 처리한다.
  --mode full   : 전부 한 번에 메모리에 올려 처리 (최대 사용량 ≈ EXPORT_MB)
  --mode stream : CHUNK_MB 단위로 나눠 처리하고 바로 버림 (최대 사용량 ≈ CHUNK_MB)
- 회차마다 $LOGS_DIRECTORY/batch.log 에 시작·끝을 남긴다.
  형식: epoch=초 event=start|end mode=… export_mb=… chunk_mb=… peak_mb=… run_seconds=… status=ok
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
            parts = [b"\x01" * MB for _ in range(a.export_mb)]   # 전부 메모리에 올림
            peak = len(parts)
            time.sleep(a.hold_s)                                  # 정렬·변환하는 동안 들고 있음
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
PYEOF
  cat > "$APP_DIR/backup_job.sh" <<'SHEOF'
#!/usr/bin/env bash
# SE-TS-002 실습용 백업 작업 (교육용)
# 메모리 크기만 한 백업 파일을 20초마다 처음부터 끝까지 읽는다 (읽은 내용은 페이지 캐시에 남는다).
# 파일은 디스크 공간을 쓰지 않는 성긴 파일(sparse file)로 만든다.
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
# $LAB_TAG — 실습 앱과 배치를 묶는 슬라이스. 실습에서는 이 1GiB를 '서버 메모리'로 본다
# (VM 전체를 메모리 부족으로 만들지 않기 위한 실습 장치)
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
# $LAB_TAG — 주문 API 메모리 한도 (도입 당시 측정값 기준으로 정함)
[Service]
MemoryMax=$API_MAX_DEFAULT
EOF
  cat > "$BATCH_DROPIN" <<EOF
# $LAB_TAG — 정산 배치가 OOM으로 죽지 않도록 보호 (운영팀 설정)
[Service]
OOMScoreAdjust=-1000
EOF
}

# 정상 상태의 설정. 실습마다 이 중 일부만 바뀐다.
write_baseline_config() {
  mkdir -p "$ETC_DIR"; touch "$ETC_DIR/$MARK"
  cat > "$ETC_DIR/api.env" <<'EOF'
# 주문 API 실행 설정 (바꾼 뒤: systemctl restart se-ts-002-api)
# CACHE_KEY: product(상품 번호로 캐시) | url(요청 주소 전체로 캐시)
# CACHE_MAX: 캐시 항목 상한 (0 = 상한 없음). 항목 하나는 약 100KB (500개 ≈ 50MB)
# CATALOG  : 상품 카탈로그 버전 (시작할 때 메모리에 올림)
CACHE_KEY=product
CACHE_MAX=500
CATALOG=v1
EOF
  cat > "$ETC_DIR/load.env" <<EOF
# 부하 설정 (실습 중에는 바꾸지 마세요)
LOAD_ARGS=$LOAD_ARGS_STD
EOF
  cat > "$ETC_DIR/batch.env" <<'EOF'
# 정산 내보내기 배치 설정 (바꾼 뒤: systemctl restart se-ts-002-batch)
# EXPORT_MODE: stream(나눠서 처리) | full(한 번에 메모리에 올려 처리)
EXPORT_MODE=stream
EXPORT_MB=960
CHUNK_MB=64
EOF
  cat > "$ETC_DIR/guard.env" <<'EOF'
# 메모리 감시 설정 (바꾼 뒤: systemctl restart se-ts-002-guard)
# GUARD_METRIC: available(MemAvailable 기준) | free(MemFree 기준)
# 사용률이 GUARD_LIMIT_PCT(%)를 연속 2번 넘으면 주문 API를 재시작
GUARD_METRIC=available
GUARD_LIMIT_PCT=85
EOF
}

remove_lab_dropins() {
  # 랩이 만든 드롭인과 set-property 가 랩 유닛에 만든 메모리·CPU 설정 파일만 지운다.
  # systemctl revert 는 쓰지 않는다 (그 유닛의 모든 드롭인을 지우기 때문).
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
      [[ -n $left ]] && c_ylw "  [lab] 직접 만든 드롭인이 남아 있어 그대로 두었습니다: $left"
    fi
  done
  return 0
}

allowed_unit() { local f; while read -r f; do [[ $1 == "$UNIT_DIR/$f" ]] && return 0; done < <(all_unit_files); return 1; }
allowed_log()  { local n; for n in "${LOGNAMES[@]}"; do [[ $1 == "$n" ]] && return 0; done; return 1; }

# shellcheck disable=SC2120  # setup 실패 trap 에서 keep-state 인자로 호출됨
cleanup_assets() {
  # manifest에 있는 것 중, 랩이 만들 수 있는 경로이고 랩 표시가 있는 것만 지운다.
  # $1 == keep-state 이면 설치 기록(STATE_DIR)은 남긴다 (setup 실패 시 복구 기록 보존)
  local keep="${1:-}" kind path u n
  [[ -f $STATE_DIR/manifest ]] || return 0
  for u in "${UNITS[@]}"; do systemctl stop "$u.service" >/dev/null 2>&1 || true; done
  systemctl stop "$SLICE" >/dev/null 2>&1 || true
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

check_host() {
  # 메모리 4GB VM 기준. cgroup v2 메모리 컨트롤러 필요
  local mem n
  grep -qw memory "$CG_ROOT/cgroup.controllers" 2>/dev/null || die "cgroup v2 메모리 컨트롤러가 없습니다($CG_ROOT/cgroup.controllers). Rocky Linux 10 또는 Ubuntu 26.04 VM에서 실행하세요."
  mem=$(awk '/^MemTotal:/{print $2}' "$MEMINFO")
  if (( mem < MIN_MEM_KB )) && [[ ${SE_TS_ALLOW_SMALL:-} != 1 ]]; then
    die "메모리가 $((mem / 1024))MiB입니다. 이 실습은 메모리 4GB VM 기준입니다(실습 2는 1GiB 슬라이스를 꽉 채움). VM 메모리를 4GB로 늘린 뒤 다시 실행하세요. (그대로 진행: sudo SE_TS_ALLOW_SMALL=1 bash lab.sh setup)"
  fi
  n=$(nproc)
  (( n >= 4 )) || c_ylw "[lab] vCPU가 ${n}개입니다. 인수시험은 vCPU 4개에서 했습니다. 응답 시간 기준을 못 맞추면 vCPU를 4개로 늘리세요."
  if [[ -n $(swapon --noheadings 2>/dev/null || true) ]]; then
    c_ylw "[lab] 스왑이 켜져 있습니다. 랩 서비스는 MemorySwapMax=0 으로 스왑을 쓰지 않게 설정합니다(실습 결과를 일정하게 하려는 설정)."
  fi
}

setup() {
  local f n
  need_root setup
  detect_os
  if installed; then info "이미 설치되어 있습니다."; return 0; fi
  check_host
  [[ $OS_TARGET == yes ]] || c_ylw "[lab] 지원 대상 버전이 아닌 OS입니다(${OS_PRETTY}). 계속 진행합니다."
  preflight
  mkdir -p "$STATE_DIR"; touch "$STATE_DIR/$MARK"
  [[ -f $STATE_DIR/manifest ]] || : > "$STATE_DIR/manifest"
  # shellcheck disable=SC2154
  trap 'rc=$?; if [[ $rc -ne 0 ]]; then c_red "[lab] 설치 중 오류(코드 $rc). 만든 자산을 정리하고 기록은 $STATE_DIR 에 남깁니다."; cleanup_assets keep-state || true; echo "rc=$rc date=$(date -Is)" >> "$STATE_DIR/setup-failed"; c_ylw "[lab] 기록까지 지우려면: sudo bash $0 cleanup"; fi' EXIT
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
  c_grn "[lab] 설치 완료 ($LAB_ID lab v$LAB_VERSION)."
  info "이번 설치로 새로 설치되거나 버전이 바뀐 패키지 $(wc -l < "$STATE_DIR/pkgs.changed")개 (목록: $STATE_DIR/pkgs.changed)"
  info "cleanup은 패키지를 지우지 않습니다. VM을 완전히 되돌리려면 스냅샷을 복원하세요."
}

# ---------------------------------------------------------------- 시나리오
stop_all() {
  systemctl stop "${UNITS[@]/%/.service}" >/dev/null 2>&1 || true
  remove_lab_dropins   # 랩 드롭인과 set-property 파일만 제거 (revert 사용 안 함)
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
  installed || die "설치되어 있지 않습니다."
  prepare_baseline
  rm -f "$STATE_DIR/current"
  c_grn "[lab] 정상 상태로 되돌렸습니다 (모든 실습 서비스 중지)."
}

start() {
  local n="${1:-}" MSG
  [[ $n =~ ^[1-4]$ ]] || die "실습 번호(1~4)를 주세요: sudo bash $0 start 1"
  need_root start
  installed || setup
  prepare_baseline
  case $n in
    1)
      sed -i 's/^CACHE_KEY=.*/CACHE_KEY=url/; s/^CACHE_MAX=.*/CACHE_MAX=0/' "$ETC_DIR/api.env"
      systemctl start se-ts-002-api se-ts-002-load
      MSG="주문 API가 몇 분 간격으로 재시작되고, 그때마다 요청이 실패한다는 신고가 들어왔습니다."
      ;;
    2)
      sed -i 's/^EXPORT_MODE=.*/EXPORT_MODE=full/' "$ETC_DIR/batch.env"
      systemctl start se-ts-002-api se-ts-002-load se-ts-002-batch
      MSG="주문 API가 짧은 간격으로 여러 번 재시작되고, 그때마다 요청이 실패한다는 신고가 들어왔습니다."
      ;;
    3)
      sed -i 's/^GUARD_METRIC=.*/GUARD_METRIC=free/' "$ETC_DIR/guard.env"
      systemctl start se-ts-002-api se-ts-002-load se-ts-002-backup se-ts-002-guard
      MSG="주문 API가 1분 남짓 간격으로 재시작되고, 그때마다 요청이 실패한다는 신고가 들어왔습니다."
      ;;
    4)
      sed -i 's/^CATALOG=.*/CATALOG=v2/' "$ETC_DIR/api.env"
      systemctl start se-ts-002-api se-ts-002-load
      MSG="주문 API가 수십 초 안에 거듭 재시작되고, 요청이 자주 실패한다는 신고가 들어왔습니다."
      ;;
  esac
  echo "$n" > "$STATE_DIR/current"
  echo
  c_ylw "== 실습 $n 시작 =="
  echo "$MSG"
  echo "앱: $BASE_URL"
  echo "로그: $API_LOG  /  부하 결과: $LOAD_LOG"
  echo "증거를 모으고 원인을 찾아 조치한 뒤:  sudo bash $0 check $n"
  echo "(증상이 충분히 나타나기까지 2~3분 기다리세요)"
}

# ---------------------------------------------------------------- 자가 확인
pass=0; fail=0
ok()   { c_grn "  [PASS] $*"; pass=$((pass+1)); }
ng()   { c_red "  [FAIL] $*"; fail=$((fail+1)); }
note() { c_ylw "  [참고] $*"; }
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
  if [[ $good -ge $((n - 1)) ]]; then ok "$label: ${n}건 중 ${good}건이 $4 응답·${5}초 미만 (가장 느린 ${worst}s)"
  else ng "$label: 기준(${n}건 중 $((n - 1))건 이상 $4 응답·${5}초 미만) 미달 — 정상 ${good}건, 가장 느린 ${worst}s(5s = 시간 초과)"; fi
}

main_pid() { systemctl show -p MainPID --value "$1" 2>/dev/null || echo 0; }
n_restarts() { systemctl show -p NRestarts --value "$1" 2>/dev/null || echo 0; }
running_cmdline() { local p; p=$(main_pid "$1"); [[ ${p:-0} -gt 0 ]] && tr '\0' ' ' < "/proc/$p/cmdline"; }
cg_of() {   # 서비스가 멈췄거나 재시작 중이면 빈 값 (루트 cgroup 값을 잘못 읽지 않도록)
  local g; g=$(systemctl show -p ControlGroup --value "$1" 2>/dev/null)
  [[ -n $g ]] && echo "$CG_ROOT$g"; return 0; }
cg_val() { cat "$1/$2" 2>/dev/null || true; }
cg_stat() { awk -v k="$2" '$1==k{print $2}' "$1/memory.stat" 2>/dev/null || true; }
cg_event() { awk -v k="$2" '$1==k{print $2}' "$1/memory.events" 2>/dev/null || echo 0; }
mib() { awk -v b="$1" 'BEGIN{ if (b=="max" || b=="") print b; else printf "%.0fMiB", b/1048576 }'; }

# 부하 기록 한 줄 판정 (앞 강의 랩에서 독립 QA를 통과한 기준을 그대로 씀). 인자: 기록줄 거절기대비율 [목표 초당 건수]
judge_load_line() {
  awk -v line="$1" -v rexp="$2" -v want="${3:-}" 'BEGIN{
    n=split(line, f, " "); for(i=1;i<=n;i++){ split(f[i], kv, "="); v[kv[1]]=kv[2] }
    m=split("target_rps window_s offered sent ok rejected exp400 error timeout skipped inflight", req, " ")
    for (i=1;i<=m;i++) if (!(req[i] in v)) miss=1
    tr=v["target_rps"]+0; w=v["window_s"]+0; off=v["offered"]+0; se=v["sent"]+0; ok=v["ok"]+0
    rj=v["rejected"]+0; e4=v["exp400"]+0; er=v["error"]+0; to=v["timeout"]+0; sk=v["skipped"]+0; inf=v["inflight"]+0
    done=ok+rj+er+to
    msg=sprintf("목표 %g/초×%.0f초=%.0f건, 보내야 함 %d, 보냄 %d, 완료 %d(성공 %d, 거절 %d, 오류 %d, 시간 초과 %d), 못 보냄 %d, 대기 %d", tr, w, tr*w, off, se, done, ok, rj, er, to, sk, inf)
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
  # 새로 기록된 10초 구간 중 연속 2개가 모두 기준을 만족해야 PASS (최대 LOAD_SETTLE_S초 기다림)
  local want got t0 lines r i a b ra rb deadline cmd wrps
  want="$LOAD_ARGS_STD"
  got=$(sed -n 's/^LOAD_ARGS=//p' "$ETC_DIR/load.env" 2>/dev/null | tail -1)
  if [[ $got != "$want" ]]; then ng "부하 설정이 바뀌었습니다 (기대: $want / 현재: ${got:-없음}). 요청을 줄이는 것은 해결이 아닙니다"; return; fi
  cmd=$(running_cmdline se-ts-002-load || true); cmd=" ${cmd% } "
  if [[ $cmd != *" $want "* ]]; then ng "실행 중인 부하 발생기 인자가 실습 기준과 다릅니다 (기대: $want / 실행 중: ${cmd:- 없음 }). 설정을 바꿨다면 되돌리고 se-ts-002-load 를 재시작하세요"; return; fi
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
  if [[ -z $b ]]; then ng "부하 발생기의 새 기록이 없습니다 (부하가 멈췄을 수 있음, $LOAD_LOG)"; return; fi
  i=0
  for r in "$ra" "$rb"; do
    i=$((i+1))
    if [[ $r == OK* ]]; then ok "부하 구간 $i 정상: ${r#OK }"; else ng "부하 구간 $i 이상: ${r#NG }"; fi
  done
}

# 관측 시작 시점의 값 (재시작·OOM 판정 기준)
mark_start() {
  T0=$(date +%s)
  PID0=$(main_pid se-ts-002-api); NR0=$(n_restarts se-ts-002-api)
  SLICE_CG="$CG_ROOT/$SLICE"; OOM0=$(cg_event "$SLICE_CG" oom_kill)
}

# 관측 중 재시작·OOM이 있었는지. 있으면 0 반환하고 이유를 RESTART_WHY 에 남김
restarted_since_start() {
  local p nr oom
  p=$(main_pid se-ts-002-api); nr=$(n_restarts se-ts-002-api); oom=$(cg_event "$SLICE_CG" oom_kill)
  RESTART_WHY=""
  [[ $p == "$PID0" && ${p:-0} -gt 0 ]] || RESTART_WHY+=" 주문 API 프로세스가 바뀜(PID $PID0→${p:-없음})"
  [[ $nr == "$NR0" ]] || RESTART_WHY+=" 자동 재시작 $((nr - NR0))회"
  [[ ${oom:-0} == "${OOM0:-0}" ]] || RESTART_WHY+=" 슬라이스 OOM kill $((oom - OOM0))회"
  [[ -n $RESTART_WHY ]]
}

report_no_restart() {
  local secs=$(( $(date +%s) - T0 ))
  if restarted_since_start; then ng "확인하는 ${secs}초 동안 재시작·OOM 발생:${RESTART_WHY}"
  else ok "확인하는 ${secs}초 동안 주문 API 재시작·OOM 없음 (PID $PID0 유지)"; fi
}

observe_until() {   # observe_until 초 : 재시작이 생기면 바로 멈춤
  local end=$(( T0 + $1 ))
  while (( $(date +%s) < end )); do restarted_since_start && return 1; sleep 2; done
  return 0
}

check_api_limit() {   # 한도 제거는 안전장치를 없애는 것
  local cg mx
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do   # 재시작 중이면 잠깐 기다림
    cg=$(cg_of se-ts-002-api); mx=""; [[ -n $cg ]] && mx=$(cg_val "$cg" memory.max)
    [[ -n $mx ]] && break; sleep "${CG_WAIT_S:-1}"
  done
  if [[ -z $mx ]]; then ng "주문 API가 실행 중이 아니어서(재시작 중일 수 있음) 메모리 한도(memory.max)를 읽지 못했습니다"; return; fi
  if [[ $mx == max ]]; then ng "주문 API 메모리 한도가 없습니다(memory.max=max). 한도를 없애면 다른 서비스까지 위험해집니다"; return; fi
  ok "주문 API 메모리 한도 memory.max=$(mib "$mx") 유지"
  [[ $mx == "$(to_bytes "$API_MAX_DEFAULT")" ]] || note "한도가 실습 시작 값($API_MAX_DEFAULT)과 다릅니다: $(mib "$mx")"
}

check_slice_limit() {
  local mx
  mx=$(cg_val "$CG_ROOT/$SLICE" memory.max)
  if [[ $mx == "$SLICE_MAX_BYTES" ]]; then ok "슬라이스('서버 메모리') 한도 1GiB 그대로"
  else ng "슬라이스 한도가 바뀌었습니다(memory.max=${mx:-읽지 못함}). 이 실습에서 슬라이스는 서버 메모리입니다. 늘리는 것은 증설이지 원인 해결이 아닙니다"; fi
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
    if restarted_since_start; then r="NG 관측 중 재시작:${RESTART_WHY}"; break; fi
    r=$(judge_growth "${s# }" 6)
    [[ $r == OK* ]] && break
    (( $(date +%s) >= deadline )) && break
    sleep 10
    cg=$(cg_of se-ts-002-api)
  done
  case $r in
    OK*) ok "주문 API 메모리(anon) 증가가 멈춤: ${r#OK }" ;;
    WAIT*) ng "메모리 증가 추세를 판정할 표본이 부족합니다: ${r#WAIT } (cgroup $cg)" ;;
    *) ng "주문 API 메모리가 계속 늘어납니다: ${r#NG } — 한도를 올리면 재시작 간격만 길어집니다" ;;
  esac
  note "실행 중 설정: ${cmd:-확인 불가} / memory.peak $(mib "$(cg_val "$cg" memory.peak)")"
  report_no_restart
}

check2() {
  local cmd line r t_end
  check_slice_limit
  systemctl is-active --quiet se-ts-002-batch && ok "정산 배치 동작 중" || ng "정산 배치가 멈춰 있습니다 (배치를 끄는 것은 해결이 아닙니다)"
  cmd=$(running_cmdline se-ts-002-batch || true)
  [[ " $cmd " == *" --export-mb 960 "* ]] || ng "실행 중인 배치의 처리량 인자가 실습 기준(--export-mb 960)과 다릅니다: ${cmd:-확인 불가}"
  # 확인을 시작한 뒤 새로 끝난 배치 1회를 기다리고(최대 90초), 최소 60초는 재시작이 없는지 본다
  line=""; t_end=$(( T0 + 90 ))
  while (( $(date +%s) < t_end )); do
    line=$(awk -v t="$T0" -F'[= ]' '$1=="epoch" && $2>t && /event=end/' "$BATCH_LOG" 2>/dev/null | tail -1 || true)
    [[ -n $line ]] && break
    restarted_since_start && break
    sleep 2
  done
  if [[ -z $line ]]; then ng "90초 안에 정산 배치 1회가 끝나지 않았습니다 (배치가 OOM으로 죽거나 멈췄을 수 있음: $BATCH_LOG)"
  else
    r=$(judge_batch_line "$line" 960 256)
    if [[ $r == OK* ]]; then ok "정산 배치 1회 정상 완료: ${r#OK }"; else ng "정산 배치: ${r#NG }"; fi
  fi
  restarted_since_start || observe_until 60 || true
  local bnr
  bnr=$(n_restarts se-ts-002-batch)
  [[ ${bnr:-0} == "${BNR0:-0}" ]] && ok "정산 배치 재시작 없음" || ng "확인하는 동안 정산 배치가 $((bnr - BNR0))회 재시작됨 (배치가 OOM으로 죽었을 수 있음)"
  report_no_restart
}

check3() {
  local cmd gr t_end restarts maxp mt mf hi=0 p
  if systemctl is-active --quiet se-ts-002-guard; then ok "메모리 감시 동작 중"
  else ng "메모리 감시가 멈춰 있습니다 (감시를 끄는 것은 해결이 아닙니다)"; fi
  systemctl is-active --quiet se-ts-002-backup && ok "백업 작업 동작 중" || ng "백업 작업이 멈춰 있습니다 (작업을 끄는 것은 해결이 아닙니다)"
  cmd=$(running_cmdline se-ts-002-guard || true); cmd=" ${cmd% } "
  if [[ $cmd == *" --metric available "* ]]; then ok "실행 중인 감시가 MemAvailable 기준(available)으로 계산"
  elif [[ $cmd == *" --metric free "* ]]; then ng "실행 중인 감시가 아직 MemFree 기준(free)입니다 (설정만 바꾸고 재시작하지 않았는지 확인)"
  else ng "실행 중인 감시 인자를 확인하지 못했습니다: ${cmd}"; fi
  if [[ $cmd == *" --limit 85 "* ]]; then ok "재시작 임계값 85% 그대로"
  else ng "재시작 임계값이 바뀌었습니다(기준 85%). 임계값을 올려 증상을 감추는 것은 해결이 아닙니다: ${cmd}"; fi
  # 90초 동안: 감시가 재시작하지 않는지, 그 사이 백업이 캐시를 다시 채웠는지(MemFree 기준 사용률 85% 이상) 본다
  t_end=$(( T0 + 90 ))
  while (( $(date +%s) < t_end )); do
    mt=$(awk '/^MemTotal:/{print $2}' "$MEMINFO"); mf=$(awk '/^MemFree:/{print $2}' "$MEMINFO")
    p=$(( (mt - mf) * 100 / mt )); (( p > hi )) && hi=$p
    restarted_since_start && break
    sleep 3
  done
  gr=$(guard_summary "$GUARD_LOG" "$T0"); restarts=${gr% *}; maxp=${gr#* }
  if (( hi >= 85 )); then ok "확인 중 페이지 캐시가 다시 찼음 (MemFree 기준 사용률 최대 ${hi}%) — 같은 상황에서 판정"
  else ng "확인 중 MemFree 기준 사용률이 최대 ${hi}%로, 캐시가 찬 상황이 재현되지 않았습니다 (백업 작업·캐시 비우기 확인). 같은 상황에서 다시 check 하세요"; fi
  if [[ $restarts -eq 0 ]]; then ok "감시 도구의 재시작 0회 (감시가 계산한 사용률 최대 ${maxp}%)"
  else ng "감시 도구가 주문 API를 ${restarts}회 재시작함 (감시가 계산한 사용률 최대 ${maxp}%)"; fi
  report_no_restart
}

check4() {
  local cmd cg reps
  cmd=$(running_cmdline se-ts-002-api || true)
  if [[ " $cmd " == *" --catalog v2 "* ]]; then ok "실행 중인 API가 카탈로그 v2 사용"
  else ng "카탈로그가 v2가 아닙니다. 업무에 필요한 기능을 되돌리는 것은 임시 완화이지 해결이 아닙니다: ${cmd:-확인 불가}"; fi
  check_api_limit
  # 최소 75초 동안, 매출 집계 요청이 3건 이상 처리되는 사이에 재시작이 없어야 함
  observe_until 75 || true
  cg=$(cg_of se-ts-002-api)
  # 접근 로그에는 시각(시:분:초)만 있으므로 check 시작 이후 처리 건수는 시작 기록 이후 줄 수로 센다
  reps=$(awk -v p="$PID0" '/^# start/{on=($3=="pid=" p)} on && $3=="/api/v1/report" && $4==200{c++} END{print c+0}' "$API_LOG" 2>/dev/null || echo 0)
  if (( reps >= 3 )); then ok "매출 집계 요청 ${reps}건 정상 처리 (현재 프로세스 기준)"
  else ng "현재 프로세스가 처리한 매출 집계 요청이 ${reps}건뿐입니다(3건 이상 필요)"; fi
  note "memory.peak $(mib "$(cg_val "$cg" memory.peak)") / memory.max $(mib "$(cg_val "$cg" memory.max)")"
  report_no_restart
}

check() {
  local n="${1:-}" cur
  [[ $n =~ ^[1-4]$ ]] || die "실습 번호(1~4)를 주세요: sudo bash $0 check 1"
  need_root check
  installed || die "설치되어 있지 않습니다. 먼저 sudo bash $0 start $n"
  cur=$(cat "$STATE_DIR/current" 2>/dev/null || true)
  [[ $cur == "$n" ]] || die "지금 진행 중인 실습은 '${cur:-없음}'입니다. 실습 $n 을 채점하려면 먼저 sudo bash $0 start $n"
  pass=0; fail=0
  echo "== 실습 $n 자가 확인 (약 2~4분) =="
  if systemctl is-active --quiet se-ts-002-api; then ok "주문 API 서비스 동작 중"
  else ng "주문 API 서비스가 멈춰 있습니다 (서비스를 멈추는 것은 해결이 아닙니다)"; fi
  if systemctl is-active --quiet se-ts-002-load; then ok "부하 발생기 동작 중"
  else ng "부하 발생기가 멈춰 있습니다 (요청을 끊는 것은 해결이 아닙니다)"; fi
  mark_start; BNR0=$(n_restarts se-ts-002-batch)
  "check$n"
  # 이미 실패가 나왔으면 부하 안정화를 오래 기다리지 않는다 (결과는 FAIL 그대로)
  [[ $fail -gt 0 ]] && LOAD_SETTLE_S=${LOAD_SETTLE_S_ONFAIL:-25}
  check_load_health
  check_probe "상품 조회" GET /api/v1/products 200 0.5
  check_probe "주문 생성" POST /api/v1/orders 201 0.5
  check_probe "매출 집계" GET /api/v1/report 200 2.0 3
  # 부하·응답 확인까지 끝난 시점에도 재시작이 없어야 함
  restarted_since_start && ng "확인 마지막 단계에서 재시작·OOM 발생:${RESTART_WHY}"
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
  echo "  참고: 설정을 바꾼 직후라면 서비스를 재시작했는지 확인하고, 1~2분 뒤 다시 check 해 보세요."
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
  echo "$LAB_ID lab v$LAB_VERSION"
  echo "OS: $OS_PRETTY (family=$OS_FAMILY, 지원 대상 버전=$OS_TARGET — 인수시험 상태는 Evidence 참조)"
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
  echo "지우지 않는 것: 설치·업그레이드된 패키지 (목록은 $PKG_REC_DIR/se-ts-lab-002-pkgs.changed.<시각>.txt 로 남김), 직접 만든 드롭인 설정"
  echo "VM을 실습 전 상태로 완전히 되돌리려면 정리 후 VM 스냅샷을 복원하세요."
  if [[ $yes != "-y" ]]; then
    read -r -p "계속할까요? [y/N] " ans
    [[ $ans == y || $ans == Y ]] || { echo "취소했습니다."; exit 0; }
  fi
  local rec
  if [[ -s $STATE_DIR/pkgs.changed ]]; then
    rec="$PKG_REC_DIR/se-ts-lab-002-pkgs.changed.$(date +%Y%m%d-%H%M%S).txt"
    [[ -e $rec ]] && rec="${rec%.txt}.$$.txt"
    cp "$STATE_DIR/pkgs.changed" "$rec" && info "패키지 변경 목록을 $rec 로 남겼습니다."
  fi
  cleanup_assets
  c_grn "[lab] 랩 자산 정리 완료. 패키지는 그대로 두었습니다."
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
