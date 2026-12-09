#!/usr/bin/env bash
# SE-TS-001 lab.sh unit tests (run in a temp directory, no root or systemd needed)
# Usage: bash lab/tests/test_lab.sh [path to lab.sh]
set -u
LABSH="$(readlink -f "${1:-$(dirname "$0")/../lab.sh}")"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
P=0; F=0
t_ok(){ echo "  PASS  $*"; P=$((P+1)); }
t_ng(){ echo "  FAIL  $*"; F=$((F+1)); }
expect(){ # expect label expected(0/1) actual-exit-code
  if [[ $2 == "$3" ]]; then t_ok "$1"; else t_ng "$1 (expected $2, got $3)"; fi; }

sandbox(){ # point every path into the temp directory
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

echo "== 1. Load judgement judge_load_line (V04-M01)"
L(){ echo "epoch=1 window_s=10.0 target_rps=$1 offered=$2 sent=$3 ok=$4 rejected=$5 exp400=${10:-$5} error=$6 timeout=$7 skipped=$8 inflight=$9 avg_s=0.01"; }
j(){ [[ $(judge_load_line "$1" "$2") == OK* ]] && echo 0 || echo 1; }
expect "Alex case 1: only 1 sent in 10 s, 1 ok → FAIL"     1 "$(j "$(L 20 1 1 1 0 0 0 0 0)" 0)"
expect "Alex case 2: all 4xx rejected → FAIL"                  1 "$(j "$(L 20 200 200 0 200 0 0 0 0)" 0)"
expect "Alex case 2': 100% rejected in lab 1 (10% expected) → FAIL" 1 "$(j "$(L 20 200 200 0 200 0 0 0 0)" 0.1)"
expect "Alex case 3: 200 sent, only 1 done → FAIL"              1 "$(j "$(L 20 200 200 1 0 0 0 0 199)" 0)"
expect "Old log format (no target/offered) → FAIL"                1 "$(j "epoch=1 sent=1 ok=1 rejected=0 exp400=0 error=0 timeout=0 skipped=0 avg_s=0" 0)"
expect "Target rate not reached (200 for 45/s) → FAIL"             1 "$(j "$(L 45 200 200 200 0 0 0 0 0)" 0)"
expect "5% backed up and not sent → FAIL"                                 1 "$(j "$(L 45 450 427 427 0 0 0 23 3)" 0)"
expect "3% timeouts → FAIL"                                      1 "$(j "$(L 45 450 450 436 0 0 14 0 2)" 0)"
expect "Pending requests pile up (inflight 120 > 45) → FAIL"               1 "$(j "$(L 45 450 450 440 0 0 0 0 120)" 0)"
expect "Normal: labs 2/4 at 45/s, all 450 ok → PASS"              0 "$(j "$(L 45 450 450 449 0 0 0 0 2)" 0)"
expect "Normal: lab 1 at 20/s, 10% rejected (partner B) → PASS"            0 "$(j "$(L 20 200 200 180 20 0 0 0 1)" 0.1)"
expect "Normal: lab 3 at 20/s, all ok → PASS"                      0 "$(j "$(L 20 199 199 199 0 0 0 0 0)" 0)"
jw(){ [[ $(judge_load_line "$1" "$2" "$3") == OK* ]] && echo 0 || echo 1; }
expect "L01-005: setting 45/s but logged target 5/s (all 50 ok) → FAIL" 1 "$(jw "$(L 5 50 50 50 0 0 0 0 0)" 0 45)"
expect "L01-005: lab 1, 200 ok, 0 rejected (no intended 400) → FAIL"  1 "$(jw "$(L 20 200 200 200 0 0 0 0 0)" 0.1 20)"
expect "L01-005: lab 1, all 20 rejections are unexpected 4xx → FAIL"           1 "$(jw "$(L 20 200 200 180 20 0 0 0 1 0)" 0.1 20)"
expect "L01-005: lab 3, 5% unexpected 4xx → FAIL"                        1 "$(jw "$(L 20 200 200 190 10 0 0 0 0 0)" 0 20)"
expect "L01-005: 30 s window → FAIL"                                1 "$(jw "$(L 45 450 450 450 0 0 0 0 0 | sed 's/window_s=10.0/window_s=30.0/')" 0 45)"
expect "L01-005: v0.5 format without exp400 → FAIL"                    1 "$(jw "$(L 45 450 450 450 0 0 0 0 0 | sed 's/ exp400=[0-9]*//')" 0 45)"
expect "L01-005: normal lab 1 (20/s, 20 intended 400s) → PASS"     0 "$(jw "$(L 20 200 200 180 20 0 0 0 1 20)" 0.1 20)"
expect "L01-005: normal labs 2/4 (45/s) → PASS"                    0 "$(jw "$(L 45 450 450 449 0 0 0 0 2)" 0 45)"

echo "== 2. check_load_health: load settings changed, no records"
sandbox clh; mkdir -p "$ETC_DIR"; sleep(){ :; }; date(){ if [[ ${1:-} == +%s ]]; then echo 1000; else command date "$@"; fi; }
RUNCMD="/usr/bin/python3 /opt/se-ts-lab/load_lab.py --url http://127.0.0.1:8080 --mode report --rps 45 "
running_cmdline(){ echo "$RUNCMD"; }
echo 'LOAD_ARGS=--mode report --rps 10' > "$ETC_DIR/load.env"
pass=0; fail=0; check_load_health 2 >/dev/null; expect "Target lowered 45→10 → FAIL" 1 $(( fail>0 ))
echo 'LOAD_ARGS=--mode report --rps 45' > "$ETC_DIR/load.env"; : > "$LOAD_LOG"
pass=0; fail=0; check_load_health 2 >/dev/null; expect "No new records → FAIL" 1 $(( fail>0 ))
{ echo "epoch=1001 window_s=10.0 target_rps=45 offered=450 sent=450 ok=450 rejected=0 exp400=0 error=0 timeout=0 skipped=0 inflight=1 avg_s=0.04"
  echo "epoch=1011 window_s=10.0 target_rps=45 offered=450 sent=450 ok=1 rejected=0 exp400=0 error=0 timeout=0 skipped=0 inflight=449 avg_s=0.04"; } > "$LOAD_LOG"
pass=0; fail=0; check_load_health 2 >/dev/null; expect "Only one of two windows OK → FAIL" 1 $(( fail>0 ))
{ echo "epoch=1001 window_s=10.0 target_rps=45 offered=450 sent=450 ok=450 rejected=0 exp400=0 error=0 timeout=0 skipped=0 inflight=1 avg_s=0.04"
  echo "epoch=1011 window_s=10.0 target_rps=45 offered=451 sent=451 ok=448 rejected=0 exp400=0 error=0 timeout=0 skipped=0 inflight=3 avg_s=0.04"; } > "$LOAD_LOG"
pass=0; fail=0; check_load_health 2 >/dev/null; expect "Both windows OK → PASS" 0 $(( fail>0 ))
G="target_rps=45 offered=450 sent=450 ok=450 rejected=0 exp400=0 error=0 timeout=0 skipped=0 inflight=1 avg_s=0.04"
B="target_rps=45 offered=450 sent=256 ok=271 rejected=0 exp400=0 error=0 timeout=30 skipped=194 inflight=79 avg_s=2.1"
{ echo "epoch=1001 window_s=10.0 $B"; echo "epoch=1011 window_s=10.0 $B"; echo "epoch=1021 window_s=10.0 $G"; echo "epoch=1031 window_s=10.0 $G"; } > "$LOAD_LOG"
pass=0; fail=0; check_load_health 2 >/dev/null; expect "Backlog drains after the fix, then 2 OK windows in a row → PASS" 0 $(( fail>0 ))
{ echo "epoch=1001 window_s=10.0 $G"; echo "epoch=1011 window_s=10.0 $G"; echo "epoch=1021 window_s=10.0 $B"; } > "$LOAD_LOG"
pass=0; fail=0; check_load_health 2 >/dev/null; expect "Last 2 windows not OK within settle time → FAIL" 1 $(( fail>0 ))
echo 'LOAD_ARGS=--mode report --rps 45' > "$ETC_DIR/load.env"
RUNCMD="/usr/bin/python3 /opt/se-ts-lab/load_lab.py --url http://127.0.0.1:8080 --mode report --rps 5 "
{ echo "epoch=1001 window_s=10.0 $G"; echo "epoch=1011 window_s=10.0 $G"; } > "$LOAD_LOG"
pass=0; fail=0; check_load_health 2 >/dev/null; expect "L01-005: file reverted to 45 but running load is --rps 5 → FAIL" 1 $(( fail>0 ))
RUNCMD="/usr/bin/python3 /opt/se-ts-lab/load_lab.py --url http://127.0.0.1:8080 --mode report --rps 45 "
L5="target_rps=5 offered=50 sent=50 ok=50 rejected=0 exp400=0 error=0 timeout=0 skipped=0 inflight=0 avg_s=0.01"
{ echo "epoch=1010 window_s=10.0 $L5"; echo "epoch=1020 window_s=10.0 $L5"; } > "$LOAD_LOG"
pass=0; fail=0; check_load_health 2 >/dev/null; expect "L01-005: setting and args 45, log shows target 5/s twice → FAIL" 1 $(( fail>0 ))
running_cmdline(){ return 1; }
{ echo "epoch=1001 window_s=10.0 $G"; echo "epoch=1011 window_s=10.0 $G"; } > "$LOAD_LOG"
pass=0; fail=0; check_load_health 2 >/dev/null; expect "L01-005: no load generator process → FAIL" 1 $(( fail>0 ))
unset -f sleep date

echo "== 3. preflight conflict check (B01)"
pf(){ preflight >/dev/null 2>&1; echo $?; }
sandbox pf0; expect "Empty VM → pass" 0 "$(pf)"
sandbox pf1; ln -s "$T/nowhere" "$APP_DIR"; expect "Broken symlink /opt/se-ts-lab → stop" 2 "$(pf)"
sandbox pf2; mkdir -p "$DROPIN_DIR"; echo "[Service]" > "$DROPIN_DIR/10-site.conf"; expect "Existing drop-in 10-site.conf → stop" 2 "$(pf)"
sandbox pf3; mkdir -p "${CTRL_DIRS[0]}/se-ts-order-api.service.d"; expect "Existing runtime drop-in directory → stop" 2 "$(pf)"
sandbox pf4; mkdir -p "$LIB_ROOT/private/se-ts-lab-batch"; expect "Existing state directory /var/lib/private/se-ts-lab-batch → stop" 2 "$(pf)"
sandbox pf5; ln -s /nonexistent "$UNIT_DIR/se-ts-load.service"; expect "Broken symlink unit file → stop" 2 "$(pf)"
sandbox pf6; echo "[Unit]" > "$UNIT_DIR/se-ts-batch.service"; expect "Same-name unit without lab tag → stop" 2 "$(pf)"
sandbox pf7; mkdir -p "$ETC_DIR"; expect "/etc/se-ts-lab without lab marker → stop" 2 "$(pf)"
hashdir(){ find "$T/$1" \( -type f -o -type l \) ! -name systemctl.log | sort | xargs -r sha256sum 2>/dev/null | sha256sum; }
sandbox pf8; mkdir -p "$DROPIN_DIR"; printf '[Service]\nCPUQuota=123%%\n' > "$DROPIN_FILE"; h0=$(hashdir pf8)
expect "V05-B01: only an untagged 40-limits.conf → stop" 2 "$(pf)"
expect "V05-B01: file hashes unchanged in that case" 0 "$([[ $(hashdir pf8) == "$h0" ]]; echo $?)"
sandbox pf9; mkdir -p "$DROPIN_DIR"; ln -s /nonexistent "$DROPIN_FILE"; expect "V05-B01: 40-limits.conf is a broken link → stop" 2 "$(pf)"
sandbox pf10; mkdir -p "$DROPIN_DIR" "$T/pf10/x"; printf '# SE-TS-001 lab\n[Service]\n' > "$T/pf10/x/real.conf"; ln -s "$T/pf10/x/real.conf" "$DROPIN_FILE"
expect "V05-B01: tagged but 40-limits.conf is a link → stop" 2 "$(pf)"
sandbox pf11; mkdir -p "$T/pf11/x"; ln -s "$T/pf11/x" "$DROPIN_DIR"; expect "V05-B01: drop-in directory is a link → stop" 2 "$(pf)"
sandbox pf12; mkdir -p "$DROPIN_DIR"; printf '# SE-TS-001 lab — lab 4 incident setting\n[Service]\nCPUQuota=50%%\n' > "$DROPIN_FILE"; expect "V05-B01: only a tagged 40-limits.conf → pass" 0 "$(pf)"
echo "== 3b. ownership check before start/reset assert_lab_owned (V05-B01)"
ao(){ assert_lab_owned >/dev/null 2>&1; echo $?; }
sandbox ao; mkdir -p "$APP_DIR" "$ETC_DIR" "$STATE_DIR" "$DROPIN_DIR"; touch "$APP_DIR/$MARK" "$ETC_DIR/$MARK" "$STATE_DIR/$MARK"
for u in se-ts-order-api se-ts-load se-ts-batch; do echo "Description=SE-TS-001 lab x" > "$UNIT_DIR/$u.service"; done
expect "Normal lab install → pass" 0 "$(ao)"
printf '[Service]\nCPUQuota=123%%\n' > "$DROPIN_FILE"; h0=$(sha256sum "$DROPIN_FILE")
expect "Untagged 40-limits.conf placed after install → stop (no overwrite)" 2 "$(ao)"
expect "That file unchanged" 0 "$([[ $(sha256sum "$DROPIN_FILE") == "$h0" ]]; echo $?)"
rm -f "$DROPIN_FILE"; echo "[Unit]" > "$UNIT_DIR/se-ts-load.service"; expect "Service file replaced by an untagged one → stop" 2 "$(ao)"

echo "== 4. drop-in cleanup remove_lab_dropins (no systemctl revert)"
sandbox dr; mkdir -p "$DROPIN_DIR" "${CTRL_DIRS[0]}/se-ts-order-api.service.d" "${CTRL_DIRS[1]}/se-ts-order-api.service.d"
printf '# SE-TS-001 lab\n[Service]\nCPUQuota=50%%\n' > "$DROPIN_FILE"; echo "[Service]" > "$DROPIN_DIR/90-student.conf"
printf "# This is a drop-in unit file extension, created via \"systemctl set-property\"\n# or an equivalent operation. Do not edit.\n[Service]\nCPUQuota=400%%\n" > "${CTRL_DIRS[0]}/se-ts-order-api.service.d/50-CPUQuota.conf"; printf "# This is a drop-in unit file extension, created via \"systemctl set-property\"\n# or an equivalent operation. Do not edit.\n[Service]\nCPUQuota=400%%\n" > "${CTRL_DIRS[1]}/se-ts-order-api.service.d/50-CPUQuota.conf"
mkdir -p "$T/dr/run/systemd/system.control/se-ts-load.service.d"; printf "[Service]\\nCPUQuota=10%%\\nMemoryMax=1G\\n" > "$T/dr/run/systemd/system.control/se-ts-load.service.d/50-CPUQuota.conf"
echo "[Service]" > "${CTRL_DIRS[1]}/se-ts-order-api.service.d/50-MemoryMax.conf"
remove_lab_dropins >/dev/null
expect "Lab drop-in 40-limits.conf removed" 1 "$([[ -e $DROPIN_FILE ]]; echo $?)"
expect "Runtime 50-CPUQuota.conf removed" 1 "$([[ -e ${CTRL_DIRS[0]}/se-ts-order-api.service.d/50-CPUQuota.conf ]]; echo $?)"
expect "Persistent 50-CPUQuota.conf removed" 1 "$([[ -e ${CTRL_DIRS[1]}/se-ts-order-api.service.d/50-CPUQuota.conf ]]; echo $?)"
expect "Student's own 90-student.conf kept" 0 "$([[ -e $DROPIN_DIR/90-student.conf ]]; echo $?)"
expect "Other property 50-MemoryMax.conf kept" 0 "$([[ -e ${CTRL_DIRS[1]}/se-ts-order-api.service.d/50-MemoryMax.conf ]]; echo $?)"
sandbox dr2; mkdir -p "${CTRL_DIRS[0]}/se-ts-order-api.service.d"; printf '[Service]\nCPUQuota=10%%\nMemoryMax=1G\n' > "${CTRL_DIRS[0]}/se-ts-order-api.service.d/50-CPUQuota.conf"
remove_lab_dropins >/dev/null
expect "V05-B01: 50-CPUQuota.conf without set-property header (other settings) kept" 0 "$([[ -f ${CTRL_DIRS[0]}/se-ts-order-api.service.d/50-CPUQuota.conf ]]; echo $?)"
sandbox dr; expect "No systemctl revert call" 1 "$(grep -qs revert "$SYSLOG" && echo 0 || echo 1)"

echo "== 5. manifest-based cleanup cleanup_assets"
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
expect "Lab directory /opt/se-ts-lab removed" 1 "$([[ -e $APP_DIR ]]; echo $?)"
expect "Tampered outside path in record (with marker) kept" 0 "$([[ -e $T/ca/precious/data ]]; echo $?)"
expect "Lab unit removed" 1 "$([[ -e $UNIT_DIR/se-ts-order-api.service ]]; echo $?)"
expect "Untagged unit kept" 0 "$([[ -e $UNIT_DIR/se-ts-load.service ]]; echo $?)"
expect "Lab log directory removed" 1 "$([[ -e $LOG_ROOT/private/se-ts-lab-api ]]; echo $?)"
expect "Install record STATE_DIR removed last" 1 "$([[ -e $STATE_DIR ]]; echo $?)"
sandbox ca2; mkdir -p "$STATE_DIR" "$T/ca2/real"; touch "$STATE_DIR/$MARK" "$T/ca2/real/$MARK"; ln -s "$T/ca2/real" "$APP_DIR"
echo "dir $APP_DIR" > "$STATE_DIR/manifest"; cleanup_assets >/dev/null
expect "/opt/se-ts-lab replaced by a symlink is not followed" 0 "$([[ -e $T/ca2/real/$MARK ]]; echo $?)"

echo "== 6. records kept when setup fails partway"
sandbox sf; need_root(){ :; }; detect_os(){ OS_FAMILY=rhel; OS_TARGET=yes; OS_PRETTY=test; }; nproc(){ echo 4; }
SNAP=0; pkg_snapshot(){ SNAP=$((SNAP+1)); echo "a 1"; (( SNAP % 2 == 0 )) && echo "newpkg 2"; return 0; }   # newpkg only in the after-install snapshot
write_app(){ mkdir -p "$APP_DIR"; touch "$APP_DIR/$MARK"; }
install_packages(){ return 0; }
write_units(){ echo "Description=SE-TS-001 lab x" > "$UNIT_DIR/se-ts-order-api.service"; return 7; }   # fail while writing units
( set -e; setup ) >/dev/null 2>&1; rc=$?
expect "setup failure exit code is non-zero" 1 $(( rc!=0 ))
expect "manifest kept after failure" 0 "$([[ -s $STATE_DIR/manifest ]]; echo $?)"
expect "setup-failed record written" 0 "$([[ -s $STATE_DIR/setup-failed ]]; echo $?)"
expect "Package change record kept (newpkg)" 0 "$(grep -q newpkg "$STATE_DIR/pkgs.changed" 2>/dev/null; echo $?)"
expect "Created app directory removed" 1 "$([[ -e $APP_DIR ]]; echo $?)"
expect "No installed marker" 1 "$([[ -e $STATE_DIR/installed ]]; echo $?)"
write_units(){ return 0; }
( set -e; setup ) >/dev/null 2>&1
expect "Retry of setup succeeds" 0 "$([[ -e $STATE_DIR/installed ]]; echo $?)"
expect "First attempt package record kept after retry" 0 "$(grep -c newpkg "$STATE_DIR/pkgs.changed" | awk '{exit !($1>=1)}'; echo $?)"

echo "== 7. package change records are never overwritten"
installed(){ [[ -f $STATE_DIR/installed ]]; }
echo "older" > "$PKG_REC_DIR/se-ts-lab-pkgs.changed.txt"
( cleanup -y ) >/dev/null 2>&1
expect "Earlier fixed-name record kept" 0 "$(grep -q older "$PKG_REC_DIR/se-ts-lab-pkgs.changed.txt"; echo $?)"
expect "New record is a new timestamped file" 0 "$(ls "$PKG_REC_DIR"/se-ts-lab-pkgs.changed.2*.txt >/dev/null 2>&1; echo $?)"

echo
echo "Result: PASS $P / FAIL $F"
[[ $F -eq 0 ]]
