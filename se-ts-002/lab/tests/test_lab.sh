#!/usr/bin/env bash
# SE-TS-002 lab.sh 단위 시험 (root 권한·systemd 없이 임시 디렉터리에서 실행)
# 사용: bash lab/tests/test_lab.sh [lab.sh 경로]
# 원칙: 판정 함수마다 경계값과 "증상만 감춘 조치가 PASS로 새는 경우(false PASS)"를 함께 시험한다.
set -u
LABSH="$(readlink -f "${1:-$(dirname "$0")/../lab.sh}")"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
P=0; F=0
t_ok(){ echo "  PASS  $*"; P=$((P+1)); }
t_ng(){ echo "  FAIL  $*"; F=$((F+1)); }
expect(){ # expect 설명 기대 실제
  if [[ $2 == "$3" ]]; then t_ok "$1"; else t_ng "$1 (기대 $2, 실제 $3)"; fi; }

echo "== 0. 버전 표기 일치 (V06-m01 후속)"
hv=$(sed -n 's/^# 버전   : v\([0-9.]*\) .*/\1/p' "$LABSH")
lv=$(sed -n 's/^LAB_VERSION="\([0-9.]*\)"$/\1/p' "$LABSH")
expect "머리말 버전($hv)과 LAB_VERSION($lv)이 같음" 0 "$([[ -n $hv && $hv == "$lv" ]]; echo $?)"
expect "lab.sh 안에 다른 강의 ID(SE-TS-001) 표기 없음" 1 "$(grep -q 'SE-TS-001' "$LABSH"; echo $?)"
CL="$(dirname "$LABSH")/cleanup.sh"
expect "cleanup.sh 가 SE-TS-002 용" 0 "$(grep -q 'SE-TS-002' "$CL" 2>/dev/null; echo $?)"

sandbox(){ # 모든 경로를 임시 디렉터리로 돌린다
  r="$T/$1"; rm -rf "$r"; mkdir -p "$r"/{etc/systemd/system,run/systemd,log,lib,root,opt,cg}
  APP_DIR=$r/opt/se-ts-lab-002; ETC_DIR=$r/etc/se-ts-lab-002; STATE_DIR=$r/lib/se-ts-lab-002
  UNIT_DIR=$r/etc/systemd/system
  API_DROPIN_DIR=$UNIT_DIR/se-ts-002-api.service.d; BATCH_DROPIN_DIR=$UNIT_DIR/se-ts-002-batch.service.d
  API_DROPIN=$API_DROPIN_DIR/40-memory.conf; BATCH_DROPIN=$BATCH_DROPIN_DIR/40-protect.conf
  CTRL_DIRS=("$r/run/systemd/system.control" "$r/etc/systemd/system.control")
  UNIT_PATHS=("$UNIT_DIR" "$r/run/systemd/system" "${CTRL_DIRS[@]}")
  LOG_ROOT=$r/log; LIB_ROOT=$r/lib; PKG_REC_DIR=$r/root; CG_ROOT=$r/cg
  LOAD_LOG=$r/log/load.log; BATCH_LOG=$r/log/batch.log; GUARD_LOG=$r/log/guard.log; API_LOG=$r/log/access.log
  MEMINFO=$r/meminfo; SYSLOG=$r/systemctl.log
}
# shellcheck disable=SC1090
source "$LABSH"
set +e +u
systemctl(){ echo "systemctl $*" >> "$SYSLOG"; case $1 in cat|is-active) return 1;; esac; return 0; }
port_in_use(){ return 1; }
c_red(){ echo "    | $*"; }; c_ylw(){ echo "    | $*"; }; c_grn(){ :; }; info(){ :; }
die(){ echo "    | die: $*"; return 2; }
eval "$(declare -f cg_of | sed '1s/cg_of/_cg_of_real/')"
eval "$(declare -f cg_stat | sed '1s/cg_stat/_cg_stat_real/')"

echo "== 1. 부하 판정 judge_load_line (SE-TS-001 v0.6 기준 재사용, 이 랩의 목표 20/초)"
L(){ echo "epoch=1 window_s=10.0 target_rps=$1 offered=$2 sent=$3 ok=$4 rejected=$5 exp400=0 error=$6 timeout=$7 skipped=$8 inflight=$9 avg_s=0.01"; }
j(){ [[ $(judge_load_line "$1" 0 20) == OK* ]] && echo 0 || echo 1; }
expect "정상: 200건 보내 199건 성공 → PASS"                      0 "$(j "$(L 20 200 200 199 0 0 0 0 1)")"
expect "재시작 중 연결 실패 5건(2.5%) → FAIL"                     1 "$(j "$(L 20 200 200 195 0 5 0 0 0)")"
expect "경계: 오류 4건(2.0%) → PASS"                              0 "$(j "$(L 20 200 200 196 0 4 0 0 0)")"
expect "10초 동안 1건만 보냄 → FAIL"                              1 "$(j "$(L 20 1 1 1 0 0 0 0 0)")"
expect "기록 목표 5/초(기준 20/초) 50건 전부 성공 → FAIL"         1 "$(j "$(L 5 50 50 50 0 0 0 0 0)")"
expect "4xx 거절 5%(의도한 거절 없는 랩) → FAIL"                  1 "$(j "$(L 20 200 200 190 10 0 0 0 0)")"
expect "밀려서 못 보냄 5% → FAIL"                                 1 "$(j "$(L 20 200 190 190 0 0 0 10 0)")"
expect "응답 대기 30건 쌓임(>20) → FAIL"                          1 "$(j "$(L 20 200 200 170 0 0 0 0 30)")"
expect "관측 구간 30초 → FAIL"                                    1 "$(j "$(L 20 600 600 600 0 0 0 0 0 | sed 's/window_s=10.0/window_s=30.0/')")"
expect "필드 누락(exp400 없음) → FAIL"                            1 "$(j "$(L 20 200 200 200 0 0 0 0 0 | sed 's/ exp400=0//')")"

echo "== 2. check_load_health: 설정·실행 인자·연속 2구간"
sandbox clh; mkdir -p "$ETC_DIR"; sleep(){ :; }; date(){ if [[ ${1:-} == +%s ]]; then echo 1000; else command date "$@"; fi; }
RUNCMD="/usr/bin/python3 /opt/se-ts-lab-002/load_lab.py --url http://127.0.0.1:8082 --rps 20 --report-every 300 "
running_cmdline(){ echo "$RUNCMD"; }
G="target_rps=20 offered=200 sent=200 ok=199 rejected=0 exp400=0 error=0 timeout=0 skipped=0 inflight=1 avg_s=0.01"
B="target_rps=20 offered=200 sent=200 ok=150 rejected=0 exp400=0 error=40 timeout=0 skipped=0 inflight=10 avg_s=0.5"
clh(){ pass=0; fail=0; check_load_health >/dev/null; echo $(( fail>0 )); }
echo 'LOAD_ARGS=--rps 5 --report-every 300' > "$ETC_DIR/load.env"
expect "부하 설정 파일을 5/초로 낮춤 → FAIL" 1 "$(clh)"
echo "LOAD_ARGS=$LOAD_ARGS_STD" > "$ETC_DIR/load.env"; : > "$LOAD_LOG"
expect "새 기록 없음 → FAIL" 1 "$(clh)"
{ echo "epoch=1001 window_s=10.0 $G"; echo "epoch=1011 window_s=10.0 $G"; } > "$LOAD_LOG"
expect "연속 2구간 정상 → PASS" 0 "$(clh)"
{ echo "epoch=1001 window_s=10.0 $G"; echo "epoch=1011 window_s=10.0 $B"; } > "$LOAD_LOG"
expect "두 번째 구간에 연결 실패(재시작) → FAIL" 1 "$(clh)"
RUNCMD="/usr/bin/python3 /opt/se-ts-lab-002/load_lab.py --url http://127.0.0.1:8082 --rps 20 --report-every 0 "
{ echo "epoch=1001 window_s=10.0 $G"; echo "epoch=1011 window_s=10.0 $G"; } > "$LOAD_LOG"
expect "파일은 그대로, 실행 중 부하만 집계 요청 빼고 재시작 → FAIL" 1 "$(clh)"
running_cmdline(){ return 1; }
expect "부하 발생기 프로세스 없음 → FAIL" 1 "$(clh)"
unset -f sleep date

echo "== 3. 메모리 증가 추세 judge_growth (실습 1·4)"
seq_mb(){ awk -v b="$1" -v r="$2" -v n="${3:-7}" 'BEGIN{for(i=0;i<n;i++) printf "%s%.0f", (i?" ":""), (b+r*10*i)*1048576}'; }
g(){ judge_growth "$1" 6 | cut -c1-2; }
expect "누수 1.3MB/초(30초 39MB) → NG"                         NG "$(g "$(seq_mb 100 1.3)")"
expect "증가 없음 → OK"                                         OK "$(g "$(seq_mb 150 0)")"
expect "경계: 30초 5.9MB → OK"                                  OK "$(g "$(seq_mb 100 0.19666)")"
expect "경계: 30초 6.0MB → NG"                                  NG "$(g "$(seq_mb 100 0.2)")"
expect "표본 6개(50초) → 판정 보류(WAIT)"                       WA "$(g "$(seq_mb 100 0 6)")"
expect "캐시가 차는 동안 늘다가 마지막 60초 평탄 → OK"          OK "$(g "$(seq_mb 50 1.3 5) $(seq_mb 102 0 7)")"
expect "앞 30초 평탄, 최근 30초 다시 증가(느린 누수 재개) → NG" NG "$(g "$(seq_mb 100 0 4) $(seq_mb 100 0.5 4 | cut -d' ' -f2-)")"
expect "한도만 올린 누수(같은 기울기, 더 높은 위치) → NG"      NG "$(g "$(seq_mb 400 1.3)")"
expect "줄어듦(캐시 비움) → OK"                                 OK "$(g "$(seq_mb 200 -1)")"

echo "== 4. 한도 표기 변환 to_bytes / finite_limit"
expect "256M → 268435456"   268435456  "$(to_bytes 256M)"
expect "1G → 1073741824"    1073741824 "$(to_bytes 1G)"
expect "숫자 그대로"        402653184  "$(to_bytes 402653184)"
expect "infinity → max"     max        "$(to_bytes infinity)"
expect "cgroup max → max"   max        "$(to_bytes max)"
expect "알 수 없는 값 → 빈 값" ""      "$(to_bytes 12X)"
expect "유한한 한도 384M"   0 "$(finite_limit 384M; echo $?)"
expect "infinity 는 유한 아님" 1 "$(finite_limit infinity; echo $?)"
expect "빈 값은 유한 아님"  1 "$(finite_limit ''; echo $?)"

echo "== 5. 정산 배치 판정 judge_batch_line (실습 2)"
BL(){ echo "epoch=1 event=end run=3 mode=$1 export_mb=$2 chunk_mb=64 peak_mb=$3 maxrss_mb=80 run_seconds=21.0 status=$4"; }
jb(){ judge_batch_line "$1" 960 256 | cut -c1-2; }
expect "stream 960MB, 최대 64MB, ok → OK"                    OK "$(jb "$(BL stream 960 64 ok)")"
expect "full 960MB 한 번에 → NG"                             NG "$(jb "$(BL full 960 960 ok)")"
expect "처리량을 480MB로 줄여 OOM 회피 → NG"                 NG "$(jb "$(BL stream 480 64 ok)")"
expect "경계: 최대 256MB → OK"                               OK "$(jb "$(BL stream 960 256 ok)")"
expect "경계: 최대 257MB → NG"                               NG "$(jb "$(BL stream 960 257 ok)")"
expect "status=fail → NG"                                    NG "$(jb "$(BL stream 960 64 fail)")"
expect "시작 기록(event=start)만 있음 → NG"                  NG "$(jb "epoch=1 event=start run=3 mode=stream export_mb=960 chunk_mb=64")"
expect "peak_mb 없는 기록 → NG"                              NG "$(jb "epoch=1 event=end mode=stream export_mb=960 status=ok")"

echo "== 6. 감시 기록 요약 guard_summary (실습 3)"
sandbox gs
{ echo "epoch=900 metric=free used_pct=97.0 limit=85 action=restart"
  echo "epoch=1005 metric=available used_pct=14.2 limit=85 action=none"
  echo "epoch=1010 metric=available used_pct=15.0 limit=85 action=none"; } > "$GUARD_LOG"
expect "확인 시작 전 재시작은 세지 않음" "0 15.0" "$(guard_summary "$GUARD_LOG" 1000)"
echo "epoch=1015 metric=free used_pct=96.3 limit=85 action=restart" >> "$GUARD_LOG"
expect "확인 중 재시작 1회, 최대 96.3%" "1 96.3" "$(guard_summary "$GUARD_LOG" 1000)"
expect "기록 파일 없음 → 0회" "0 0.0" "$(guard_summary "$T/none.log" 1000)"

# ------------------------------------------------------------------ 실습별 check 함수 (가짜 시계·가짜 cgroup)
NOW=1000
date(){ if [[ ${1:-} == +%s ]]; then echo "$NOW"; else command date "$@"; fi; }
sleep(){ NOW=$(( NOW + ${1%.*} )); }
fakecg(){ # API cgroup 경로를 만들고 memory.max 를 쓴다
  mkdir -p "$CG_ROOT/api" "$CG_ROOT/$SLICE"; echo "$1" > "$CG_ROOT/api/memory.max"; echo "oom_kill 0" > "$CG_ROOT/$SLICE/memory.events"; }
cg_of(){ echo "$CG_ROOT/api"; }
ANON_BASE=100; ANON_RATE=0
cg_stat(){ awk -v b="$ANON_BASE" -v r="$ANON_RATE" -v n="$NOW" 'BEGIN{printf "%.0f\n", (b + r*(n-1000))*1048576}'; }
APIPID=4242; NRS=0
main_pid(){ case $1 in se-ts-002-api) echo "$APIPID";; *) echo 77;; esac; }
n_restarts(){ case $1 in se-ts-002-api) echo "$NRS";; *) echo "${BATCH_NRS:-0}";; esac; }
run_check(){ pass=0; fail=0; NOW=1000; mark_start; BNR0=$(n_restarts se-ts-002-batch); "$1" >/dev/null 2>&1; echo $(( fail>0 )); }

echo "== 7. 실습 1 check1: 누수 판정과 증상 감추기"
sandbox c1; fakecg 268435456; running_cmdline(){ echo "python3 order_api_lab.py --cache-key product --cache-max 500 --catalog v1"; }
ANON_RATE=0;   expect "캐시 키 수정 → 메모리 평탄 → PASS"                     0 "$(run_check check1)"
ANON_RATE=1.3; expect "그대로 누수 → FAIL"                                      1 "$(run_check check1)"
fakecg 2147483648; expect "한도만 2GiB로 올림(누수 계속) → FAIL"               1 "$(run_check check1)"
fakecg max; ANON_RATE=0; expect "한도 제거(memory.max=max), 메모리는 평탄 → FAIL" 1 "$(run_check check1)"
fakecg 268435456
main_pid(){ case $1 in se-ts-002-api) (( NOW > 1030 )) && echo 5555 || echo 4242;; *) echo 77;; esac; }
expect "관측 중 재시작(주기적 재시작으로 감춤) → FAIL"                           1 "$(run_check check1)"
main_pid(){ case $1 in se-ts-002-api) echo "$APIPID";; *) echo 77;; esac; }
ANON_RATE=0.15; expect "느린 누수 30초 4.5MB(기준 6MB 미만) → PASS(허용 오차)"  0 "$(run_check check1)"

echo "== 8. 실습 2 check2: 배치·슬라이스"
sandbox c2; fakecg 268435456; echo "$SLICE_MAX_BYTES" > "$CG_ROOT/$SLICE/memory.max"
systemctl(){ echo "systemctl $*" >> "$SYSLOG"; case $1 in is-active) return 0;; cat) return 1;; esac; return 0; }
running_cmdline(){ echo "python3 export_batch.py --mode stream --export-mb 960 --chunk-mb 64"; }
echo "epoch=1020 event=end run=2 mode=stream export_mb=960 chunk_mb=64 peak_mb=64 maxrss_mb=75 run_seconds=20.0 status=ok" > "$BATCH_LOG"
expect "stream 으로 바꿈 → PASS"                                         0 "$(run_check check2)"
echo "epoch=1020 event=end run=2 mode=full export_mb=960 chunk_mb=64 peak_mb=960 maxrss_mb=975 run_seconds=20.0 status=ok" > "$BATCH_LOG"
expect "full 그대로(배치 보호값만 지움 등) → FAIL"                       1 "$(run_check check2)"
echo "epoch=1020 event=end run=2 mode=stream export_mb=960 chunk_mb=64 peak_mb=64 maxrss_mb=75 run_seconds=20.0 status=ok" > "$BATCH_LOG"
echo "2147483648" > "$CG_ROOT/$SLICE/memory.max"
expect "슬라이스 한도를 2GiB로 늘림 → FAIL"                              1 "$(run_check check2)"
echo "$SLICE_MAX_BYTES" > "$CG_ROOT/$SLICE/memory.max"
running_cmdline(){ echo "python3 export_batch.py --mode stream --export-mb 480 --chunk-mb 64"; }
expect "실행 중 배치 처리량을 480으로 줄임 → FAIL"                       1 "$(run_check check2)"
running_cmdline(){ echo "python3 export_batch.py --mode stream --export-mb 960 --chunk-mb 64"; }
echo "epoch=990 event=end run=1 mode=stream export_mb=960 chunk_mb=64 peak_mb=64 maxrss_mb=75 run_seconds=20.0 status=ok" > "$BATCH_LOG"
expect "확인 시작 전 기록만 있음(새 회차 없음) → FAIL"                  1 "$(run_check check2)"
echo "epoch=1020 event=end run=2 mode=stream export_mb=960 chunk_mb=64 peak_mb=64 maxrss_mb=75 run_seconds=20.0 status=ok" > "$BATCH_LOG"
n_restarts(){ case $1 in se-ts-002-api) echo "$NRS";; *) (( NOW > 1010 )) && echo 3 || echo 0;; esac; }
expect "보호값을 지워 배치가 대신 OOM으로 재시작됨 → FAIL"               1 "$(run_check check2)"
n_restarts(){ case $1 in se-ts-002-api) echo "$NRS";; *) echo 0;; esac; }
echo "oom_kill 0" > "$CG_ROOT/$SLICE/memory.events"
cg_event(){ if [[ $2 == oom_kill ]] && (( NOW > 1030 )); then echo 1; else echo 0; fi; }
expect "관측 중 슬라이스 OOM kill 1회 → FAIL"                            1 "$(run_check check2)"
unset -f cg_event; cg_event(){ awk -v k="$2" '$1==k{print $2}' "$1/memory.events" 2>/dev/null || echo 0; }

echo "== 9. 실습 3 check3: 감시 기준·임계값·캐시 재현"
sandbox c3; fakecg 268435456
mi(){ printf 'MemTotal: 4000000 kB\nMemFree: %s kB\nMemAvailable: 3400000 kB\n' "$1" > "$MEMINFO"; }
GARGS="--metric available --limit 85"
running_cmdline(){ case $1 in se-ts-002-guard) echo "python3 mem_guard.py $GARGS --unit se-ts-002-api.service";; *) echo x;; esac; }
: > "$GUARD_LOG"; mi 100000
expect "available 기준으로 바꿈, 캐시 찬 상태에서 재시작 없음 → PASS"        0 "$(run_check check3)"
GARGS="--metric free --limit 85"
expect "free 기준 그대로 → FAIL"                                              1 "$(run_check check3)"
GARGS="--metric free --limit 99"
expect "free 기준에 임계값만 99%로 올림 → FAIL"                                1 "$(run_check check3)"
GARGS="--metric available --limit 85"; mi 3000000
expect "캐시를 비운 뒤 다시 차지 않음(백업 멈춤 등, 같은 상황 아님) → FAIL"   1 "$(run_check check3)"
mi 100000; echo "epoch=1040 metric=free used_pct=97.5 limit=85 action=restart" > "$GUARD_LOG"
expect "확인 중 감시가 재시작함 → FAIL"                                        1 "$(run_check check3)"
: > "$GUARD_LOG"
systemctl(){ echo "systemctl $*" >> "$SYSLOG"; case $1 in is-active) [[ $3 == se-ts-002-guard ]] && return 1; return 0;; cat) return 1;; esac; return 0; }
expect "감시 서비스 중지 → FAIL"                                               1 "$(run_check check3)"
systemctl(){ echo "systemctl $*" >> "$SYSLOG"; case $1 in is-active) return 0;; cat) return 1;; esac; return 0; }

echo "== 10. 실습 4 check4: 기능 유지와 한도"
sandbox c4; fakecg 402653184
running_cmdline(){ echo "python3 order_api_lab.py --cache-key product --cache-max 500 --catalog v2"; }
{ echo "# start pid=4242 catalog=v2(200MB) cache_key=product cache_max=500"
  for i in 1 2 3 4 5; do echo "10:00:0$i GET /api/v1/report 200 0.31 50"; done; } > "$API_LOG"
expect "한도 384MiB로 올림, v2 유지, 집계 5건 → PASS"                      0 "$(run_check check4)"
running_cmdline(){ echo "python3 order_api_lab.py --cache-key product --cache-max 500 --catalog v1"; }
expect "카탈로그를 v1으로 되돌림 → FAIL"                                     1 "$(run_check check4)"
running_cmdline(){ echo "python3 order_api_lab.py --cache-key product --cache-max 500 --catalog v2"; }
fakecg max
expect "한도 제거(MemoryMax=infinity) → FAIL"                                1 "$(run_check check4)"
fakecg 402653184
{ echo "# start pid=1111 catalog=v2(200MB) cache_key=product cache_max=500"
  for i in 1 2 3 4 5; do echo "10:00:0$i GET /api/v1/report 200 0.31 50"; done
  echo "# start pid=4242 catalog=v2(200MB) cache_key=product cache_max=500"
  echo "10:01:00 GET /api/v1/report 200 0.31 50"; } > "$API_LOG"
expect "이전 프로세스의 집계만 많고 현재 프로세스는 1건 → FAIL"            1 "$(run_check check4)"
unset -f date sleep cg_of cg_stat main_pid n_restarts running_cmdline

echo "== 11. 호스트 조건 check_host"
eval "$(declare -f check_host | sed '1s/check_host/_check_host_real/')"
sandbox ch; mkdir -p "$CG_ROOT"; nproc(){ echo 4; }; swapon(){ :; }
check_host(){ ( die(){ exit 2; }; _check_host_real ); }
echo "cpuset cpu io memory pids" > "$CG_ROOT/cgroup.controllers"
printf 'MemTotal: 3800000 kB\n' > "$MEMINFO"
expect "4GB VM, cgroup v2 memory → 통과" 0 "$(check_host >/dev/null 2>&1; echo $?)"
printf 'MemTotal: 1900000 kB\n' > "$MEMINFO"
expect "2GB VM → 중단" 2 "$(check_host >/dev/null 2>&1; echo $?)"
expect "2GB VM + SE_TS_ALLOW_SMALL=1 → 통과" 0 "$(SE_TS_ALLOW_SMALL=1 check_host >/dev/null 2>&1; echo $?)"
printf 'MemTotal: 3800000 kB\n' > "$MEMINFO"; echo "cpuset cpu io pids" > "$CG_ROOT/cgroup.controllers"
expect "memory 컨트롤러 없음 → 중단" 2 "$(check_host >/dev/null 2>&1; echo $?)"
unset -f nproc swapon

echo "== 12. preflight 충돌 검사"
pf(){ preflight >/dev/null 2>&1; echo $?; }
hashdir(){ find "$T/$1" \( -type f -o -type l \) ! -name systemctl.log | sort | xargs -r sha256sum 2>/dev/null | sha256sum; }
sandbox pf0; expect "빈 VM → 통과" 0 "$(pf)"
sandbox pf1; ln -s "$T/nowhere" "$APP_DIR"; expect "끊어진 심볼릭 링크 /opt/se-ts-lab-002 → 중단" 2 "$(pf)"
sandbox pf2; mkdir -p "$API_DROPIN_DIR"; echo "[Service]" > "$API_DROPIN_DIR/10-site.conf"; expect "기존 API 드롭인 10-site.conf → 중단" 2 "$(pf)"
sandbox pf3; mkdir -p "${CTRL_DIRS[0]}/se-ts-002-api.service.d"; expect "기존 런타임 드롭인 디렉터리 → 중단" 2 "$(pf)"
sandbox pf4; mkdir -p "$LIB_ROOT/private/se-ts-002-backup"; expect "기존 상태 디렉터리 /var/lib/private/se-ts-002-backup → 중단" 2 "$(pf)"
sandbox pf5; ln -s /nonexistent "$UNIT_DIR/se-ts-002-load.service"; expect "끊어진 심볼릭 링크 유닛 파일 → 중단" 2 "$(pf)"
sandbox pf6; echo "[Unit]" > "$UNIT_DIR/se-ts-002-guard.service"; expect "랩 표시 없는 같은 이름 유닛 → 중단" 2 "$(pf)"
sandbox pf7; echo "[Slice]" > "$UNIT_DIR/$SLICE"; expect "랩 표시 없는 같은 이름 슬라이스 → 중단" 2 "$(pf)"
sandbox pf8; mkdir -p "$ETC_DIR"; expect "랩 표시 없는 /etc/se-ts-lab-002 → 중단" 2 "$(pf)"
sandbox pf9; mkdir -p "$BATCH_DROPIN_DIR"; printf '[Service]\nOOMScoreAdjust=-500\n' > "$BATCH_DROPIN"; h0=$(hashdir pf9)
expect "랩 표시 없는 40-protect.conf → 중단" 2 "$(pf)"
expect "위 경우 전후 파일 해시 같음" 0 "$([[ $(hashdir pf9) == "$h0" ]]; echo $?)"
sandbox pf10; mkdir -p "$API_DROPIN_DIR" "$T/pf10/x"; printf '# SE-TS-002 lab\n[Service]\n' > "$T/pf10/x/real.conf"; ln -s "$T/pf10/x/real.conf" "$API_DROPIN"
expect "랩 표시가 있어도 40-memory.conf 가 링크 → 중단" 2 "$(pf)"
sandbox pf11; mkdir -p "$T/pf11/x"; ln -s "$T/pf11/x" "$API_DROPIN_DIR"; expect "드롭인 디렉터리가 링크 → 중단" 2 "$(pf)"
sandbox pf12; mkdir -p "$API_DROPIN_DIR"; printf '# SE-TS-002 lab — 메모리 한도\n[Service]\nMemoryMax=256M\n' > "$API_DROPIN"; expect "랩 표시 있는 40-memory.conf 만 있음 → 통과" 0 "$(pf)"
sandbox pf13; mkdir -p "$T/pf13/opt/se-ts-lab"; touch "$T/pf13/opt/se-ts-lab/.se-ts-lab-owned"; expect "SE-TS-001 랩이 설치된 VM(다른 경로·다른 표시) → 통과" 0 "$(pf)"
sandbox pf14; mkdir -p "$APP_DIR"; touch "$APP_DIR/.se-ts-lab-owned"; expect "SE-TS-001 표시만 있는 /opt/se-ts-lab-002 → 중단" 2 "$(pf)"

echo "== 13. start·reset 전 소유 확인 assert_lab_owned"
ao(){ assert_lab_owned >/dev/null 2>&1; echo $?; }
sandbox ao; mkdir -p "$APP_DIR" "$ETC_DIR" "$STATE_DIR"; touch "$APP_DIR/$MARK" "$ETC_DIR/$MARK" "$STATE_DIR/$MARK"
while read -r f; do echo "# SE-TS-002 lab" > "$UNIT_DIR/$f"; done < <(all_unit_files)
write_dropins
expect "정상 랩 설치 → 통과" 0 "$(ao)"
printf '[Service]\nMemoryMax=9G\n' > "$API_DROPIN"; h0=$(sha256sum "$API_DROPIN")
expect "설치 뒤 누가 표시 없는 40-memory.conf 를 둠 → 중단(덮어쓰지 않음)" 2 "$(ao)"
expect "위 파일 내용 그대로" 0 "$([[ $(sha256sum "$API_DROPIN") == "$h0" ]]; echo $?)"
write_dropins; echo "[Unit]" > "$UNIT_DIR/se-ts-002-load.service"; expect "표시 없는 서비스 파일로 바뀜 → 중단" 2 "$(ao)"
echo "# SE-TS-002 lab" > "$UNIT_DIR/se-ts-002-load.service"; echo "[Slice]" > "$UNIT_DIR/$SLICE"; expect "표시 없는 슬라이스 파일로 바뀜 → 중단" 2 "$(ao)"

echo "== 14. 드롭인 정리 remove_lab_dropins (systemctl revert 미사용)"
SP="# This is a drop-in unit file extension, created via \"systemctl set-property\"\n# or an equivalent operation. Do not edit.\n"
sandbox dr; write_dropins; echo "[Service]" > "$API_DROPIN_DIR/90-student.conf"
mkdir -p "${CTRL_DIRS[0]}/se-ts-002-api.service.d" "${CTRL_DIRS[1]}/se-ts-002-api.service.d" "${CTRL_DIRS[1]}/$SLICE.d" "${CTRL_DIRS[0]}/se-ts-002-load.service.d"
printf "${SP}[Service]\nMemoryMax=402653184\n" > "${CTRL_DIRS[0]}/se-ts-002-api.service.d/50-MemoryMax.conf"
printf "${SP}[Service]\nMemoryMax=402653184\n" > "${CTRL_DIRS[1]}/se-ts-002-api.service.d/50-MemoryMax.conf"
printf "${SP}[Slice]\nMemoryMax=2147483648\n" > "${CTRL_DIRS[1]}/$SLICE.d/50-MemoryMax.conf"
printf "${SP}[Service]\nMemoryMax=1G\n" > "${CTRL_DIRS[0]}/se-ts-002-load.service.d/50-MemoryMax.conf"
printf "${SP}[Service]\nEnvironment=X=1\n" > "${CTRL_DIRS[1]}/se-ts-002-api.service.d/50-Environment.conf"
remove_lab_dropins >/dev/null
expect "랩 드롭인 40-memory.conf 삭제" 1 "$([[ -e $API_DROPIN ]]; echo $?)"
expect "랩 드롭인 40-protect.conf 삭제" 1 "$([[ -e $BATCH_DROPIN ]]; echo $?)"
expect "런타임 set-property 50-MemoryMax.conf 삭제" 1 "$([[ -e ${CTRL_DIRS[0]}/se-ts-002-api.service.d/50-MemoryMax.conf ]]; echo $?)"
expect "영구 set-property 50-MemoryMax.conf 삭제" 1 "$([[ -e ${CTRL_DIRS[1]}/se-ts-002-api.service.d/50-MemoryMax.conf ]]; echo $?)"
expect "슬라이스 set-property 50-MemoryMax.conf 삭제" 1 "$([[ -e ${CTRL_DIRS[1]}/$SLICE.d/50-MemoryMax.conf ]]; echo $?)"
expect "직접 만든 90-student.conf 보존" 0 "$([[ -e $API_DROPIN_DIR/90-student.conf ]]; echo $?)"
expect "메모리 외 설정 50-Environment.conf 보존" 0 "$([[ -e ${CTRL_DIRS[1]}/se-ts-002-api.service.d/50-Environment.conf ]]; echo $?)"
expect "랩이 set-property 대상으로 삼지 않는 부하 발생기 설정 보존" 0 "$([[ -e ${CTRL_DIRS[0]}/se-ts-002-load.service.d/50-MemoryMax.conf ]]; echo $?)"
sandbox dr2; mkdir -p "${CTRL_DIRS[0]}/se-ts-002-api.service.d"; printf '[Service]\nMemoryMax=1G\n' > "${CTRL_DIRS[0]}/se-ts-002-api.service.d/50-MemoryMax.conf"
remove_lab_dropins >/dev/null
expect "set-property 머리말 없는 50-MemoryMax.conf 보존" 0 "$([[ -f ${CTRL_DIRS[0]}/se-ts-002-api.service.d/50-MemoryMax.conf ]]; echo $?)"
expect "systemctl revert 호출 없음" 1 "$(grep -qs revert "$SYSLOG" && echo 0 || echo 1)"

echo "== 15. manifest 기반 정리 cleanup_assets"
sandbox ca; mkdir -p "$APP_DIR" "$ETC_DIR" "$STATE_DIR"
touch "$APP_DIR/$MARK" "$ETC_DIR/$MARK" "$STATE_DIR/$MARK"
echo "# SE-TS-002 lab" > "$UNIT_DIR/se-ts-002-api.service"; echo "# SE-TS-002 lab" > "$UNIT_DIR/$SLICE"
echo "[Unit] other" > "$UNIT_DIR/se-ts-002-load.service"
mkdir -p "$T/ca/precious"; touch "$T/ca/precious/$MARK" "$T/ca/precious/data"
mkdir -p "$LOG_ROOT/private/se-ts-002-api" "$LIB_ROOT/private/se-ts-002-backup"
{ echo "dir $STATE_DIR"; echo "dir $APP_DIR"; echo "dir $ETC_DIR"; echo "dir $T/ca/precious"
  echo "unit $UNIT_DIR/se-ts-002-api.service"; echo "unit $UNIT_DIR/$SLICE"; echo "unit $UNIT_DIR/se-ts-002-load.service"; echo "unit $T/ca/precious/x.service"
  echo "logname se-ts-002-api"; echo "logname se-ts-002-backup"; echo "logname ../../etc"; } > "$STATE_DIR/manifest"
cleanup_assets >/dev/null
expect "랩 디렉터리 /opt/se-ts-lab-002 삭제" 1 "$([[ -e $APP_DIR ]]; echo $?)"
expect "기록이 조작된 외부 경로(표시 있음) 보존" 0 "$([[ -e $T/ca/precious/data ]]; echo $?)"
expect "랩 유닛 삭제" 1 "$([[ -e $UNIT_DIR/se-ts-002-api.service ]]; echo $?)"
expect "랩 슬라이스 삭제" 1 "$([[ -e $UNIT_DIR/$SLICE ]]; echo $?)"
expect "랩 표시 없는 유닛 보존" 0 "$([[ -e $UNIT_DIR/se-ts-002-load.service ]]; echo $?)"
expect "랩 로그 디렉터리 삭제" 1 "$([[ -e $LOG_ROOT/private/se-ts-002-api ]]; echo $?)"
expect "백업 상태 디렉터리(성긴 파일) 삭제" 1 "$([[ -e $LIB_ROOT/private/se-ts-002-backup ]]; echo $?)"
expect "설치 기록 STATE_DIR 마지막에 삭제" 1 "$([[ -e $STATE_DIR ]]; echo $?)"
sandbox ca2; mkdir -p "$STATE_DIR" "$T/ca2/real"; touch "$STATE_DIR/$MARK" "$T/ca2/real/$MARK"; ln -s "$T/ca2/real" "$APP_DIR"
echo "dir $APP_DIR" > "$STATE_DIR/manifest"; cleanup_assets >/dev/null
expect "심볼릭 링크로 바뀐 /opt/se-ts-lab-002 는 따라가지 않음" 0 "$([[ -e $T/ca2/real/$MARK ]]; echo $?)"

echo "== 16. setup 중간 실패 시 기록 보존"
sandbox sf; need_root(){ :; }; detect_os(){ OS_FAMILY=rhel; OS_TARGET=yes; OS_PRETTY=test; }; check_host(){ :; }
SNAP=0; pkg_snapshot(){ SNAP=$((SNAP+1)); echo "a 1"; (( SNAP % 2 == 0 )) && echo "newpkg 2"; return 0; }
write_app(){ mkdir -p "$APP_DIR"; touch "$APP_DIR/$MARK"; }
install_packages(){ return 0; }
write_units(){ echo "# SE-TS-002 lab" > "$UNIT_DIR/se-ts-002-api.service"; return 7; }
( set -e; setup ) >/dev/null 2>&1; rc=$?
expect "setup 실패 종료 코드 0이 아님" 1 $(( rc!=0 ))
expect "실패 후 manifest 보존" 0 "$([[ -s $STATE_DIR/manifest ]]; echo $?)"
expect "실패 기록 setup-failed 남김" 0 "$([[ -s $STATE_DIR/setup-failed ]]; echo $?)"
expect "패키지 변경 기록 보존(newpkg)" 0 "$(grep -q newpkg "$STATE_DIR/pkgs.changed" 2>/dev/null; echo $?)"
expect "만든 앱 디렉터리는 정리" 1 "$([[ -e $APP_DIR ]]; echo $?)"
expect "installed 표시 없음" 1 "$([[ -e $STATE_DIR/installed ]]; echo $?)"
write_units(){ return 0; }
( set -e; setup ) >/dev/null 2>&1
expect "재시도 setup 성공" 0 "$([[ -e $STATE_DIR/installed ]]; echo $?)"
expect "installed 기록에 강의 ID와 버전" 0 "$(grep -q "lab=SE-TS-002 version=$LAB_VERSION " "$STATE_DIR/installed"; echo $?)"
expect "manifest 에 슬라이스 유닛 기록" 0 "$(grep -qx "unit $UNIT_DIR/$SLICE" "$STATE_DIR/manifest"; echo $?)"

echo "== 17. 패키지 변경 기록을 덮어쓰지 않음"
installed(){ [[ -f $STATE_DIR/installed ]]; }
echo "older" > "$PKG_REC_DIR/se-ts-lab-002-pkgs.changed.txt"
( cleanup -y ) >/dev/null 2>&1
expect "이전 기록 보존" 0 "$(grep -q older "$PKG_REC_DIR/se-ts-lab-002-pkgs.changed.txt"; echo $?)"
expect "새 기록은 시각이 붙은 새 파일" 0 "$(ls "$PKG_REC_DIR"/se-ts-lab-002-pkgs.changed.2*.txt >/dev/null 2>&1; echo $?)"

echo "== 18. 서비스가 재시작 중일 때 루트 cgroup 값을 읽지 않음"
sandbox c18; mkdir -p "$CG_ROOT"; echo 999 > "$CG_ROOT/memory.max"; printf 'anon 5000000000\n' > "$CG_ROOT/memory.stat"
systemctl(){ if [[ $1 == show && $* == *ControlGroup* ]]; then echo "${FAKE_CG-}"; fi; return 0; }
FAKE_CG="";  expect "ControlGroup 없음 → cg_of 빈 값" "" "$(_cg_of_real se-ts-002-api)"
FAKE_CG="/se_ts_002.slice/se-ts-002-api.service"
expect "ControlGroup 있음 → 서비스 cgroup 경로" "$CG_ROOT/se_ts_002.slice/se-ts-002-api.service" "$(_cg_of_real se-ts-002-api)"
cg_of(){ _cg_of_real "$@"; }; FAKE_CG=""; pass=0; fail=0; check_api_limit > "$T/c18.out" 2>&1; out=$(cat "$T/c18.out")
expect "재시작 중 → 루트 memory.max(999)를 한도로 보고하지 않고 NG" 1 "$(( fail>0 ))"
expect "재시작 중 → 메시지에 '실행 중이 아니어서'" 0 "$(grep -q '실행 중이 아니어서' <<< "$out"; echo $?)"
expect "재시작 중 → cg_stat이 루트 anon을 읽지 않음" "" "$(_cg_stat_real "$(_cg_of_real se-ts-002-api)" anon)"
expect "(대조) 경로가 있으면 cg_stat이 값을 읽음" 5000000000 "$(_cg_stat_real "$CG_ROOT" anon)"

echo
echo "결과: PASS $P / FAIL $F"
[[ $F -eq 0 ]]
