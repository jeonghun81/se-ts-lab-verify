#!/usr/bin/env bash
# SE-TS-001 lab.sh 단위 시험 (root 권한·systemd 없이 임시 디렉터리에서 실행)
# 사용: bash lab/tests/test_lab.sh [lab.sh 경로]
set -u
LABSH="$(readlink -f "${1:-$(dirname "$0")/../lab.sh}")"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
P=0; F=0
t_ok(){ echo "  PASS  $*"; P=$((P+1)); }
t_ng(){ echo "  FAIL  $*"; F=$((F+1)); }
expect(){ # expect 설명 기대(0/1) 실제종료코드
  if [[ $2 == "$3" ]]; then t_ok "$1"; else t_ng "$1 (기대 $2, 실제 $3)"; fi; }

sandbox(){ # 모든 경로를 임시 디렉터리로 돌린다
  local r="$T/$1"; rm -rf "$r"; mkdir -p "$r"/{etc/systemd/system,run/systemd,log,lib,root,opt}
  APP_DIR=$r/opt/se-ts-lab; ETC_DIR=$r/etc/se-ts-lab; STATE_DIR=$r/lib/se-ts-lab
  UNIT_DIR=$r/etc/systemd/system; DROPIN_DIR=$UNIT_DIR/se-ts-order-api.service.d; DROPIN_FILE=$DROPIN_DIR/40-limits.conf
  CTRL_DIRS=("$r/run/systemd/system.control" "$r/etc/systemd/system.control")
  UNIT_PATHS=("$UNIT_DIR" "$r/run/systemd/system" "${CTRL_DIRS[@]}")
  LOG_ROOT=$r/log; LIB_ROOT=$r/lib; PKG_REC_DIR=$r/root
  LOAD_LOG=$r/log/load.log; SYSLOG=$r/systemctl.log
}
# shellcheck disable=SC1090
source "$LABSH"
set +e +u
systemctl(){ echo "systemctl $*" >> "$SYSLOG"; case $1 in cat|is-active) return 1;; esac; return 0; }
port_in_use(){ return 1; }
c_red(){ echo "    | $*"; }; c_ylw(){ echo "    | $*"; }; c_grn(){ :; }; info(){ :; }
die(){ echo "    | die: $*"; return 2; }

echo "== 1. 부하 판정 judge_load_line (V04-M01)"
L(){ echo "epoch=1 window_s=10.0 target_rps=$1 offered=$2 sent=$3 ok=$4 rejected=$5 exp400=${10:-$5} error=$6 timeout=$7 skipped=$8 inflight=$9 avg_s=0.01"; }
j(){ [[ $(judge_load_line "$1" "$2") == OK* ]] && echo 0 || echo 1; }
expect "Alex 사례 1: 10초 동안 1건만 보내고 1건 성공 → FAIL"     1 "$(j "$(L 20 1 1 1 0 0 0 0 0)" 0)"
expect "Alex 사례 2: 100건 모두 4xx 거절 → FAIL"                  1 "$(j "$(L 20 200 200 0 200 0 0 0 0)" 0)"
expect "Alex 사례 2': 실습1(거절 10% 기대)에서도 100% 거절 → FAIL" 1 "$(j "$(L 20 200 200 0 200 0 0 0 0)" 0.1)"
expect "Alex 사례 3: 200건 보내고 1건만 완료 → FAIL"              1 "$(j "$(L 20 200 200 1 0 0 0 0 199)" 0)"
expect "이전 형식 기록(목표·offered 없음) → FAIL"                1 "$(j "epoch=1 sent=1 ok=1 rejected=0 exp400=0 error=0 timeout=0 skipped=0 avg_s=0" 0)"
expect "목표 요청률 미달(45/초 목표에 200건) → FAIL"             1 "$(j "$(L 45 200 200 200 0 0 0 0 0)" 0)"
expect "밀려서 못 보냄 5% → FAIL"                                 1 "$(j "$(L 45 450 427 427 0 0 0 23 3)" 0)"
expect "시간 초과 3% → FAIL"                                      1 "$(j "$(L 45 450 450 436 0 0 14 0 2)" 0)"
expect "대기 요청이 쌓임(inflight 120 > 45) → FAIL"               1 "$(j "$(L 45 450 450 440 0 0 0 0 120)" 0)"
expect "정상: 실습 2·4 45/초 450건 전부 성공 → PASS"              0 "$(j "$(L 45 450 450 449 0 0 0 0 2)" 0)"
expect "정상: 실습 1 20/초, 거절 10%(제휴몰 B) → PASS"            0 "$(j "$(L 20 200 200 180 20 0 0 0 1)" 0.1)"
expect "정상: 실습 3 20/초 전부 성공 → PASS"                      0 "$(j "$(L 20 199 199 199 0 0 0 0 0)" 0)"
jw(){ [[ $(judge_load_line "$1" "$2" "$3") == OK* ]] && echo 0 || echo 1; }
expect "L01-005: 기준 45/초인데 기록 목표 5/초(50건 전부 성공) → FAIL" 1 "$(jw "$(L 5 50 50 50 0 0 0 0 0)" 0 45)"
expect "L01-005: 실습 1 정상 200건·거절 0건(의도한 400 없음) → FAIL"  1 "$(jw "$(L 20 200 200 200 0 0 0 0 0)" 0.1 20)"
expect "L01-005: 실습 1 거절 20건이 모두 의도 밖 4xx → FAIL"           1 "$(jw "$(L 20 200 200 180 20 0 0 0 1 0)" 0.1 20)"
expect "L01-005: 실습 3 의도 밖 4xx 5% → FAIL"                        1 "$(jw "$(L 20 200 200 190 10 0 0 0 0 0)" 0 20)"
expect "L01-005: 관측 구간 30초 → FAIL"                                1 "$(jw "$(L 45 450 450 450 0 0 0 0 0 | sed 's/window_s=10.0/window_s=30.0/')" 0 45)"
expect "L01-005: exp400 필드 없는 v0.5 형식 → FAIL"                    1 "$(jw "$(L 45 450 450 450 0 0 0 0 0 | sed 's/ exp400=[0-9]*//')" 0 45)"
expect "L01-005: 정상 실습 1 (기준 20/초, 의도한 400 20건) → PASS"     0 "$(jw "$(L 20 200 200 180 20 0 0 0 1 20)" 0.1 20)"
expect "L01-005: 정상 실습 2·4 (기준 45/초) → PASS"                    0 "$(jw "$(L 45 450 450 449 0 0 0 0 2)" 0 45)"

echo "== 2. check_load_health: 부하 설정 변경·기록 없음"
sandbox clh; mkdir -p "$ETC_DIR"; sleep(){ :; }; date(){ if [[ ${1:-} == +%s ]]; then echo 1000; else command date "$@"; fi; }
RUNCMD="/usr/bin/python3 /opt/se-ts-lab/load_lab.py --url http://127.0.0.1:8080 --mode report --rps 45 "
running_cmdline(){ echo "$RUNCMD"; }
echo 'LOAD_ARGS=--mode report --rps 10' > "$ETC_DIR/load.env"
pass=0; fail=0; check_load_health 2 >/dev/null; expect "목표를 45→10으로 낮춤 → FAIL" 1 $(( fail>0 ))
echo 'LOAD_ARGS=--mode report --rps 45' > "$ETC_DIR/load.env"; : > "$LOAD_LOG"
pass=0; fail=0; check_load_health 2 >/dev/null; expect "새 기록 없음 → FAIL" 1 $(( fail>0 ))
{ echo "epoch=1001 window_s=10.0 target_rps=45 offered=450 sent=450 ok=450 rejected=0 exp400=0 error=0 timeout=0 skipped=0 inflight=1 avg_s=0.04"
  echo "epoch=1011 window_s=10.0 target_rps=45 offered=450 sent=450 ok=1 rejected=0 exp400=0 error=0 timeout=0 skipped=0 inflight=449 avg_s=0.04"; } > "$LOAD_LOG"
pass=0; fail=0; check_load_health 2 >/dev/null; expect "두 구간 중 하나만 정상 → FAIL" 1 $(( fail>0 ))
{ echo "epoch=1001 window_s=10.0 target_rps=45 offered=450 sent=450 ok=450 rejected=0 exp400=0 error=0 timeout=0 skipped=0 inflight=1 avg_s=0.04"
  echo "epoch=1011 window_s=10.0 target_rps=45 offered=451 sent=451 ok=448 rejected=0 exp400=0 error=0 timeout=0 skipped=0 inflight=3 avg_s=0.04"; } > "$LOAD_LOG"
pass=0; fail=0; check_load_health 2 >/dev/null; expect "두 구간 모두 정상 → PASS" 0 $(( fail>0 ))
G="target_rps=45 offered=450 sent=450 ok=450 rejected=0 exp400=0 error=0 timeout=0 skipped=0 inflight=1 avg_s=0.04"
B="target_rps=45 offered=450 sent=256 ok=271 rejected=0 exp400=0 error=0 timeout=30 skipped=194 inflight=79 avg_s=2.1"
{ echo "epoch=1001 window_s=10.0 $B"; echo "epoch=1011 window_s=10.0 $B"; echo "epoch=1021 window_s=10.0 $G"; echo "epoch=1031 window_s=10.0 $G"; } > "$LOAD_LOG"
pass=0; fail=0; check_load_health 2 >/dev/null; expect "조치 직후 밀린 요청이 빠진 뒤 연속 2구간 정상 → PASS" 0 $(( fail>0 ))
{ echo "epoch=1001 window_s=10.0 $G"; echo "epoch=1011 window_s=10.0 $G"; echo "epoch=1021 window_s=10.0 $B"; } > "$LOAD_LOG"
pass=0; fail=0; check_load_health 2 >/dev/null; expect "안정화 시간 안에 마지막 연속 2구간이 정상이 아님 → FAIL" 1 $(( fail>0 ))
echo 'LOAD_ARGS=--mode report --rps 45' > "$ETC_DIR/load.env"
RUNCMD="/usr/bin/python3 /opt/se-ts-lab/load_lab.py --url http://127.0.0.1:8080 --mode report --rps 5 "
{ echo "epoch=1001 window_s=10.0 $G"; echo "epoch=1011 window_s=10.0 $G"; } > "$LOAD_LOG"
pass=0; fail=0; check_load_health 2 >/dev/null; expect "L01-005: 파일은 45로 되돌렸지만 실행 중 부하는 --rps 5 → FAIL" 1 $(( fail>0 ))
RUNCMD="/usr/bin/python3 /opt/se-ts-lab/load_lab.py --url http://127.0.0.1:8080 --mode report --rps 45 "
L5="target_rps=5 offered=50 sent=50 ok=50 rejected=0 exp400=0 error=0 timeout=0 skipped=0 inflight=0 avg_s=0.01"
{ echo "epoch=1010 window_s=10.0 $L5"; echo "epoch=1020 window_s=10.0 $L5"; } > "$LOAD_LOG"
pass=0; fail=0; check_load_health 2 >/dev/null; expect "L01-005: 설정·실행 인자는 45, 로그는 목표 5/초 두 구간 → FAIL" 1 $(( fail>0 ))
running_cmdline(){ return 1; }
{ echo "epoch=1001 window_s=10.0 $G"; echo "epoch=1011 window_s=10.0 $G"; } > "$LOAD_LOG"
pass=0; fail=0; check_load_health 2 >/dev/null; expect "L01-005: 부하 발생기 프로세스 없음 → FAIL" 1 $(( fail>0 ))
unset -f sleep date

echo "== 3. preflight 충돌 검사 (B01)"
pf(){ preflight >/dev/null 2>&1; echo $?; }
sandbox pf0; expect "빈 VM → 통과" 0 "$(pf)"
sandbox pf1; ln -s "$T/nowhere" "$APP_DIR"; expect "끊어진 심볼릭 링크 /opt/se-ts-lab → 중단" 2 "$(pf)"
sandbox pf2; mkdir -p "$DROPIN_DIR"; echo "[Service]" > "$DROPIN_DIR/10-site.conf"; expect "기존 드롭인 10-site.conf → 중단" 2 "$(pf)"
sandbox pf3; mkdir -p "${CTRL_DIRS[0]}/se-ts-order-api.service.d"; expect "기존 런타임 드롭인 디렉터리 → 중단" 2 "$(pf)"
sandbox pf4; mkdir -p "$LIB_ROOT/private/se-ts-lab-batch"; expect "기존 상태 디렉터리 /var/lib/private/se-ts-lab-batch → 중단" 2 "$(pf)"
sandbox pf5; ln -s /nonexistent "$UNIT_DIR/se-ts-load.service"; expect "끊어진 심볼릭 링크 유닛 파일 → 중단" 2 "$(pf)"
sandbox pf6; echo "[Unit]" > "$UNIT_DIR/se-ts-batch.service"; expect "랩 표시 없는 같은 이름 유닛 → 중단" 2 "$(pf)"
sandbox pf7; mkdir -p "$ETC_DIR"; expect "랩 표시 없는 /etc/se-ts-lab → 중단" 2 "$(pf)"
hashdir(){ find "$T/$1" \( -type f -o -type l \) ! -name systemctl.log | sort | xargs -r sha256sum 2>/dev/null | sha256sum; }
sandbox pf8; mkdir -p "$DROPIN_DIR"; printf '[Service]\nCPUQuota=123%%\n' > "$DROPIN_FILE"; h0=$(hashdir pf8)
expect "V05-B01: 랩 표시 없는 40-limits.conf 하나만 있음 → 중단" 2 "$(pf)"
expect "V05-B01: 위 경우 전후 파일 해시 같음" 0 "$([[ $(hashdir pf8) == "$h0" ]]; echo $?)"
sandbox pf9; mkdir -p "$DROPIN_DIR"; ln -s /nonexistent "$DROPIN_FILE"; expect "V05-B01: 40-limits.conf 가 끊어진 링크 → 중단" 2 "$(pf)"
sandbox pf10; mkdir -p "$DROPIN_DIR" "$T/pf10/x"; printf '# SE-TS-001 lab\n[Service]\n' > "$T/pf10/x/real.conf"; ln -s "$T/pf10/x/real.conf" "$DROPIN_FILE"
expect "V05-B01: 랩 표시가 있어도 40-limits.conf 가 링크 → 중단" 2 "$(pf)"
sandbox pf11; mkdir -p "$T/pf11/x"; ln -s "$T/pf11/x" "$DROPIN_DIR"; expect "V05-B01: 드롭인 디렉터리가 링크 → 중단" 2 "$(pf)"
sandbox pf12; mkdir -p "$DROPIN_DIR"; printf '# SE-TS-001 lab — 실습 4 장애 설정\n[Service]\nCPUQuota=50%%\n' > "$DROPIN_FILE"; expect "V05-B01: 랩 표시 있는 40-limits.conf 만 있음 → 통과" 0 "$(pf)"
echo "== 3b. start·reset 전 소유 확인 assert_lab_owned (V05-B01)"
ao(){ assert_lab_owned >/dev/null 2>&1; echo $?; }
sandbox ao; mkdir -p "$APP_DIR" "$ETC_DIR" "$STATE_DIR" "$DROPIN_DIR"; touch "$APP_DIR/$MARK" "$ETC_DIR/$MARK" "$STATE_DIR/$MARK"
for u in se-ts-order-api se-ts-load se-ts-batch; do echo "Description=SE-TS-001 lab x" > "$UNIT_DIR/$u.service"; done
expect "정상 랩 설치 → 통과" 0 "$(ao)"
printf '[Service]\nCPUQuota=123%%\n' > "$DROPIN_FILE"; h0=$(sha256sum "$DROPIN_FILE")
expect "설치 뒤 누가 표시 없는 40-limits.conf 를 둠 → 중단(덮어쓰지 않음)" 2 "$(ao)"
expect "위 파일 내용 그대로" 0 "$([[ $(sha256sum "$DROPIN_FILE") == "$h0" ]]; echo $?)"
rm -f "$DROPIN_FILE"; echo "[Unit]" > "$UNIT_DIR/se-ts-load.service"; expect "표시 없는 서비스 파일로 바뀜 → 중단" 2 "$(ao)"

echo "== 4. 드롭인 정리 remove_lab_dropins (systemctl revert 미사용)"
sandbox dr; mkdir -p "$DROPIN_DIR" "${CTRL_DIRS[0]}/se-ts-order-api.service.d" "${CTRL_DIRS[1]}/se-ts-order-api.service.d"
printf '# SE-TS-001 lab\n[Service]\nCPUQuota=50%%\n' > "$DROPIN_FILE"; echo "[Service]" > "$DROPIN_DIR/90-student.conf"
printf "# This is a drop-in unit file extension, created via \"systemctl set-property\"\n# or an equivalent operation. Do not edit.\n[Service]\nCPUQuota=400%%\n" > "${CTRL_DIRS[0]}/se-ts-order-api.service.d/50-CPUQuota.conf"; printf "# This is a drop-in unit file extension, created via \"systemctl set-property\"\n# or an equivalent operation. Do not edit.\n[Service]\nCPUQuota=400%%\n" > "${CTRL_DIRS[1]}/se-ts-order-api.service.d/50-CPUQuota.conf"
mkdir -p "$T/dr/run/systemd/system.control/se-ts-load.service.d"; printf "[Service]\\nCPUQuota=10%%\\nMemoryMax=1G\\n" > "$T/dr/run/systemd/system.control/se-ts-load.service.d/50-CPUQuota.conf"
echo "[Service]" > "${CTRL_DIRS[1]}/se-ts-order-api.service.d/50-MemoryMax.conf"
remove_lab_dropins >/dev/null
expect "랩 드롭인 40-limits.conf 삭제" 1 "$([[ -e $DROPIN_FILE ]]; echo $?)"
expect "런타임 50-CPUQuota.conf 삭제" 1 "$([[ -e ${CTRL_DIRS[0]}/se-ts-order-api.service.d/50-CPUQuota.conf ]]; echo $?)"
expect "영구 50-CPUQuota.conf 삭제" 1 "$([[ -e ${CTRL_DIRS[1]}/se-ts-order-api.service.d/50-CPUQuota.conf ]]; echo $?)"
expect "직접 만든 90-student.conf 보존" 0 "$([[ -e $DROPIN_DIR/90-student.conf ]]; echo $?)"
expect "다른 속성 50-MemoryMax.conf 보존" 0 "$([[ -e ${CTRL_DIRS[1]}/se-ts-order-api.service.d/50-MemoryMax.conf ]]; echo $?)"
sandbox dr2; mkdir -p "${CTRL_DIRS[0]}/se-ts-order-api.service.d"; printf '[Service]\nCPUQuota=10%%\nMemoryMax=1G\n' > "${CTRL_DIRS[0]}/se-ts-order-api.service.d/50-CPUQuota.conf"
remove_lab_dropins >/dev/null
expect "V05-B01: set-property 머리말 없는 50-CPUQuota.conf(다른 설정 포함) 보존" 0 "$([[ -f ${CTRL_DIRS[0]}/se-ts-order-api.service.d/50-CPUQuota.conf ]]; echo $?)"
sandbox dr; expect "systemctl revert 호출 없음" 1 "$(grep -qs revert "$SYSLOG" && echo 0 || echo 1)"

echo "== 5. manifest 기반 정리 cleanup_assets"
sandbox ca; mkdir -p "$APP_DIR" "$ETC_DIR" "$STATE_DIR" "$r/outside"; r=$T/ca
touch "$APP_DIR/$MARK" "$ETC_DIR/$MARK" "$STATE_DIR/$MARK"
echo "Description=SE-TS-001 lab order API" > "$UNIT_DIR/se-ts-order-api.service"
echo "[Unit] other" > "$UNIT_DIR/se-ts-load.service"
mkdir -p "$T/ca/precious"; touch "$T/ca/precious/$MARK" "$T/ca/precious/data"
mkdir -p "$LOG_ROOT/private/se-ts-lab-api"
{ echo "dir $STATE_DIR"; echo "dir $APP_DIR"; echo "dir $ETC_DIR"; echo "dir $T/ca/precious"
  echo "unit $UNIT_DIR/se-ts-order-api.service"; echo "unit $UNIT_DIR/se-ts-load.service"; echo "unit $T/ca/precious/x.service"
  echo "logname se-ts-lab-api"; echo "logname ../../etc"; } > "$STATE_DIR/manifest"
cleanup_assets >/dev/null
expect "랩 디렉터리 /opt/se-ts-lab 삭제" 1 "$([[ -e $APP_DIR ]]; echo $?)"
expect "기록이 조작된 외부 경로(마커 있음) 보존" 0 "$([[ -e $T/ca/precious/data ]]; echo $?)"
expect "랩 유닛 삭제" 1 "$([[ -e $UNIT_DIR/se-ts-order-api.service ]]; echo $?)"
expect "랩 표시 없는 유닛 보존" 0 "$([[ -e $UNIT_DIR/se-ts-load.service ]]; echo $?)"
expect "랩 로그 디렉터리 삭제" 1 "$([[ -e $LOG_ROOT/private/se-ts-lab-api ]]; echo $?)"
expect "설치 기록 STATE_DIR 마지막에 삭제" 1 "$([[ -e $STATE_DIR ]]; echo $?)"
sandbox ca2; mkdir -p "$STATE_DIR" "$T/ca2/real"; touch "$STATE_DIR/$MARK" "$T/ca2/real/$MARK"; ln -s "$T/ca2/real" "$APP_DIR"
echo "dir $APP_DIR" > "$STATE_DIR/manifest"; cleanup_assets >/dev/null
expect "심볼릭 링크로 바뀐 /opt/se-ts-lab 은 따라가지 않음" 0 "$([[ -e $T/ca2/real/$MARK ]]; echo $?)"

echo "== 6. setup 중간 실패 시 기록 보존"
sandbox sf; need_root(){ :; }; detect_os(){ OS_FAMILY=rhel; OS_TARGET=yes; OS_PRETTY=test; }; nproc(){ echo 4; }
SNAP=0; pkg_snapshot(){ SNAP=$((SNAP+1)); echo "a 1"; (( SNAP % 2 == 0 )) && echo "newpkg 2"; return 0; }   # 설치 후 스냅샷에만 newpkg
write_app(){ mkdir -p "$APP_DIR"; touch "$APP_DIR/$MARK"; }
install_packages(){ return 0; }
write_units(){ echo "Description=SE-TS-001 lab x" > "$UNIT_DIR/se-ts-order-api.service"; return 7; }   # 유닛 작성 단계에서 실패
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
expect "재시도 후에도 첫 시도 패키지 기록 유지" 0 "$(grep -c newpkg "$STATE_DIR/pkgs.changed" | awk '{exit !($1>=1)}'; echo $?)"

echo "== 7. 패키지 변경 기록을 덮어쓰지 않음"
installed(){ [[ -f $STATE_DIR/installed ]]; }
echo "older" > "$PKG_REC_DIR/se-ts-lab-pkgs.changed.txt"
( cleanup -y ) >/dev/null 2>&1
expect "이전 고정 이름 기록 보존" 0 "$(grep -q older "$PKG_REC_DIR/se-ts-lab-pkgs.changed.txt"; echo $?)"
expect "새 기록은 시각이 붙은 새 파일" 0 "$(ls "$PKG_REC_DIR"/se-ts-lab-pkgs.changed.2*.txt >/dev/null 2>&1; echo $?)"

echo
echo "결과: PASS $P / FAIL $F"
[[ $F -eq 0 ]]
