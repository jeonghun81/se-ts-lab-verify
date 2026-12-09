#!/usr/bin/env bash
# SE-TS-002 lab.sh unit tests (run in a temp directory, no root or systemd needed)
# Usage: bash lab/tests/test_lab.sh [path to lab.sh]
# Rule: test each judge function at its boundaries and against "a fix that only hides the symptom but passes" (false PASS).
set -u
LABSH="$(readlink -f "${1:-$(dirname "$0")/../lab.sh}")"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
P=0; F=0
t_ok(){ echo "  PASS  $*"; P=$((P+1)); }
t_ng(){ echo "  FAIL  $*"; F=$((F+1)); }
expect(){ # expect label expected actual
  if [[ $2 == "$3" ]]; then t_ok "$1"; else t_ng "$1 (expected $2, got $3)"; fi; }

echo "== 0. version strings match (V06-m01 follow-up)"
hv=$(sed -n 's/^# Version: \(en-[0-9.]*\) .*/\1/p' "$LABSH")
lv=$(sed -n 's/^LAB_VERSION="\(en-[0-9.]*\)"$/\1/p' "$LABSH")
expect "header version ($hv) equals LAB_VERSION ($lv)" 0 "$([[ -n $hv && $hv == "$lv" ]]; echo $?)"
expect "no other lecture ID (SE-TS-001) in lab.sh" 1 "$(grep -q 'SE-TS-001' "$LABSH"; echo $?)"
CL="$(dirname "$LABSH")/cleanup.sh"
expect "cleanup.sh is for SE-TS-002" 0 "$(grep -q 'SE-TS-002' "$CL" 2>/dev/null; echo $?)"

sandbox(){ # point every path into the temp directory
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

echo "== 1. load judge judge_load_line (rules reused from SE-TS-001 v0.6, target 20/s in this lab)"
L(){ echo "epoch=1 window_s=10.0 target_rps=$1 offered=$2 sent=$3 ok=$4 rejected=$5 exp400=0 error=$6 timeout=$7 skipped=$8 inflight=$9 avg_s=0.01"; }
j(){ [[ $(judge_load_line "$1" 0 20) == OK* ]] && echo 0 || echo 1; }
expect "normal: 200 sent, 199 ok -> PASS"                      0 "$(j "$(L 20 200 200 199 0 0 0 0 1)")"
expect "5 connect failures during a restart (2.5%) -> FAIL"                     1 "$(j "$(L 20 200 200 195 0 5 0 0 0)")"
expect "boundary: 4 errors (2.0%) -> PASS"                              0 "$(j "$(L 20 200 200 196 0 4 0 0 0)")"
expect "only 1 request in 10 s -> FAIL"                              1 "$(j "$(L 20 1 1 1 0 0 0 0 0)")"
expect "logged target 5/s (lab value 20/s), all 50 ok -> FAIL"         1 "$(j "$(L 5 50 50 50 0 0 0 0 0)")"
expect "5% 4xx rejections (lab has no intended rejections) -> FAIL"                  1 "$(j "$(L 20 200 200 190 10 0 0 0 0)")"
expect "5% not sent (backlog) -> FAIL"                                 1 "$(j "$(L 20 200 190 190 0 0 0 10 0)")"
expect "30 responses waiting (>20) -> FAIL"                          1 "$(j "$(L 20 200 200 170 0 0 0 0 30)")"
expect "30 s window -> FAIL"                                    1 "$(j "$(L 20 600 600 600 0 0 0 0 0 | sed 's/window_s=10.0/window_s=30.0/')")"
expect "missing field (no exp400) -> FAIL"                            1 "$(j "$(L 20 200 200 200 0 0 0 0 0 | sed 's/ exp400=0//')")"

echo "== 2. check_load_health: settings, running args, 2 windows in a row"
sandbox clh; mkdir -p "$ETC_DIR"; sleep(){ :; }; date(){ if [[ ${1:-} == +%s ]]; then echo 1000; else command date "$@"; fi; }
RUNCMD="/usr/bin/python3 /opt/se-ts-lab-002/load_lab.py --url http://127.0.0.1:8082 --rps 20 --report-every 300 "
running_cmdline(){ echo "$RUNCMD"; }
G="target_rps=20 offered=200 sent=200 ok=199 rejected=0 exp400=0 error=0 timeout=0 skipped=0 inflight=1 avg_s=0.01"
B="target_rps=20 offered=200 sent=200 ok=150 rejected=0 exp400=0 error=40 timeout=0 skipped=0 inflight=10 avg_s=0.5"
clh(){ pass=0; fail=0; check_load_health >/dev/null; echo $(( fail>0 )); }
echo 'LOAD_ARGS=--rps 5 --report-every 300' > "$ETC_DIR/load.env"
expect "load settings file lowered to 5/s -> FAIL" 1 "$(clh)"
echo "LOAD_ARGS=$LOAD_ARGS_STD" > "$ETC_DIR/load.env"; : > "$LOAD_LOG"
expect "no new records -> FAIL" 1 "$(clh)"
{ echo "epoch=1001 window_s=10.0 $G"; echo "epoch=1011 window_s=10.0 $G"; } > "$LOAD_LOG"
expect "2 good windows in a row -> PASS" 0 "$(clh)"
{ echo "epoch=1001 window_s=10.0 $G"; echo "epoch=1011 window_s=10.0 $B"; } > "$LOAD_LOG"
expect "connect failures in the 2nd window (restart) -> FAIL" 1 "$(clh)"
RUNCMD="/usr/bin/python3 /opt/se-ts-lab-002/load_lab.py --url http://127.0.0.1:8082 --rps 20 --report-every 0 "
{ echo "epoch=1001 window_s=10.0 $G"; echo "epoch=1011 window_s=10.0 $G"; } > "$LOAD_LOG"
expect "file unchanged, running load restarted without report requests -> FAIL" 1 "$(clh)"
running_cmdline(){ return 1; }
expect "no load generator process -> FAIL" 1 "$(clh)"
unset -f sleep date

echo "== 3. memory growth trend judge_growth (labs 1 and 4)"
seq_mb(){ awk -v b="$1" -v r="$2" -v n="${3:-7}" 'BEGIN{for(i=0;i<n;i++) printf "%s%.0f", (i?" ":""), (b+r*10*i)*1048576}'; }
g(){ judge_growth "$1" 6 | cut -c1-2; }
expect "leak 1.3MB/s (39MB per 30 s) -> NG"                         NG "$(g "$(seq_mb 100 1.3)")"
expect "no growth -> OK"                                         OK "$(g "$(seq_mb 150 0)")"
expect "boundary: 5.9MB per 30 s -> OK"                                  OK "$(g "$(seq_mb 100 0.19666)")"
expect "boundary: 6.0MB per 30 s -> NG"                                  NG "$(g "$(seq_mb 100 0.2)")"
expect "6 samples (50 s) -> no verdict yet (WAIT)"                       WA "$(g "$(seq_mb 100 0 6)")"
expect "grows while the cache fills, flat for the last 60 s -> OK"          OK "$(g "$(seq_mb 50 1.3 5) $(seq_mb 102 0 7)")"
expect "flat 30 s, then growing again for the last 30 s (slow leak resumes) -> NG" NG "$(g "$(seq_mb 100 0 4) $(seq_mb 100 0.5 4 | cut -d' ' -f2-)")"
expect "leak with only the limit raised (same slope, higher level) -> NG"      NG "$(g "$(seq_mb 400 1.3)")"
expect "shrinking (cache dropped) -> OK"                                 OK "$(g "$(seq_mb 200 -1)")"

echo "== 4. limit notation to_bytes / finite_limit"
expect "256M → 268435456"   268435456  "$(to_bytes 256M)"
expect "1G → 1073741824"    1073741824 "$(to_bytes 1G)"
expect "plain number"        402653184  "$(to_bytes 402653184)"
expect "infinity → max"     max        "$(to_bytes infinity)"
expect "cgroup max → max"   max        "$(to_bytes max)"
expect "unknown value -> empty" ""      "$(to_bytes 12X)"
expect "finite limit 384M"   0 "$(finite_limit 384M; echo $?)"
expect "infinity is not finite" 1 "$(finite_limit infinity; echo $?)"
expect "empty is not finite"  1 "$(finite_limit ''; echo $?)"

echo "== 5. settlement batch judge judge_batch_line (lab 2)"
BL(){ echo "epoch=1 event=end run=3 mode=$1 export_mb=$2 chunk_mb=64 peak_mb=$3 maxrss_mb=80 run_seconds=21.0 status=$4"; }
jb(){ judge_batch_line "$1" 960 256 | cut -c1-2; }
expect "stream 960MB, peak 64MB, ok -> OK"                    OK "$(jb "$(BL stream 960 64 ok)")"
expect "full 960MB at once -> NG"                             NG "$(jb "$(BL full 960 960 ok)")"
expect "export cut to 480MB to dodge the OOM kill -> NG"                 NG "$(jb "$(BL stream 480 64 ok)")"
expect "boundary: peak 256MB -> OK"                               OK "$(jb "$(BL stream 960 256 ok)")"
expect "boundary: peak 257MB -> NG"                               NG "$(jb "$(BL stream 960 257 ok)")"
expect "status=fail → NG"                                    NG "$(jb "$(BL stream 960 64 fail)")"
expect "only a start record (event=start) -> NG"                  NG "$(jb "epoch=1 event=start run=3 mode=stream export_mb=960 chunk_mb=64")"
expect "record without peak_mb -> NG"                              NG "$(jb "epoch=1 event=end mode=stream export_mb=960 status=ok")"

echo "== 6. guard log summary guard_summary (lab 3)"
sandbox gs
{ echo "epoch=900 metric=free used_pct=97.0 limit=85 action=restart"
  echo "epoch=1005 metric=available used_pct=14.2 limit=85 action=none"
  echo "epoch=1010 metric=available used_pct=15.0 limit=85 action=none"; } > "$GUARD_LOG"
expect "restarts before the check started are not counted" "0 15.0" "$(guard_summary "$GUARD_LOG" 1000)"
echo "epoch=1015 metric=free used_pct=96.3 limit=85 action=restart" >> "$GUARD_LOG"
expect "1 restart during the check, peak 96.3%" "1 96.3" "$(guard_summary "$GUARD_LOG" 1000)"
expect "no log file -> 0" "0 0.0" "$(guard_summary "$T/none.log" 1000)"

# ------------------------------------------------------------------ per-lab check functions (fake clock, fake cgroup)
NOW=1000
date(){ if [[ ${1:-} == +%s ]]; then echo "$NOW"; else command date "$@"; fi; }
sleep(){ NOW=$(( NOW + ${1%.*} )); }
fakecg(){ # create the API cgroup path and write memory.max
  mkdir -p "$CG_ROOT/api" "$CG_ROOT/$SLICE"; echo "$1" > "$CG_ROOT/api/memory.max"; echo "oom_kill 0" > "$CG_ROOT/$SLICE/memory.events"; }
cg_of(){ echo "$CG_ROOT/api"; }
ANON_BASE=100; ANON_RATE=0
cg_stat(){ awk -v b="$ANON_BASE" -v r="$ANON_RATE" -v n="$NOW" 'BEGIN{printf "%.0f\n", (b + r*(n-1000))*1048576}'; }
APIPID=4242; NRS=0
main_pid(){ case $1 in se-ts-002-api) echo "$APIPID";; *) echo 77;; esac; }
n_restarts(){ case $1 in se-ts-002-api) echo "$NRS";; *) echo "${BATCH_NRS:-0}";; esac; }
run_check(){ pass=0; fail=0; NOW=1000; mark_start; BNR0=$(n_restarts se-ts-002-batch); "$1" >/dev/null 2>&1; echo $(( fail>0 )); }

echo "== 7. lab 1 check1: leak verdict and hidden symptoms"
sandbox c1; fakecg 268435456; running_cmdline(){ echo "python3 order_api_lab.py --cache-key product --cache-max 500 --catalog v1"; }
ANON_RATE=0;   expect "cache key fixed -> memory flat -> PASS"                     0 "$(run_check check1)"
ANON_RATE=1.3; expect "still leaking -> FAIL"                                      1 "$(run_check check1)"
fakecg 2147483648; expect "limit raised to 2GiB only (leak goes on) -> FAIL"               1 "$(run_check check1)"
fakecg max; ANON_RATE=0; expect "limit removed (memory.max=max), memory flat -> FAIL" 1 "$(run_check check1)"
fakecg 268435456
main_pid(){ case $1 in se-ts-002-api) (( NOW > 1030 )) && echo 5555 || echo 4242;; *) echo 77;; esac; }
expect "restart during the check (hidden by scheduled restarts) -> FAIL"                           1 "$(run_check check1)"
main_pid(){ case $1 in se-ts-002-api) echo "$APIPID";; *) echo 77;; esac; }
ANON_RATE=0.15; expect "slow leak 4.5MB per 30 s (under the 6MB limit) -> PASS (tolerance)"  0 "$(run_check check1)"

echo "== 8. lab 2 check2: batch and slice"
sandbox c2; fakecg 268435456; echo "$SLICE_MAX_BYTES" > "$CG_ROOT/$SLICE/memory.max"
systemctl(){ echo "systemctl $*" >> "$SYSLOG"; case $1 in is-active) return 0;; cat) return 1;; esac; return 0; }
running_cmdline(){ echo "python3 export_batch.py --mode stream --export-mb 960 --chunk-mb 64"; }
echo "epoch=1020 event=end run=2 mode=stream export_mb=960 chunk_mb=64 peak_mb=64 maxrss_mb=75 run_seconds=20.0 status=ok" > "$BATCH_LOG"
expect "switched to stream -> PASS"                                         0 "$(run_check check2)"
echo "epoch=1020 event=end run=2 mode=full export_mb=960 chunk_mb=64 peak_mb=960 maxrss_mb=975 run_seconds=20.0 status=ok" > "$BATCH_LOG"
expect "still full (only the batch protection removed, etc.) -> FAIL"                       1 "$(run_check check2)"
echo "epoch=1020 event=end run=2 mode=stream export_mb=960 chunk_mb=64 peak_mb=64 maxrss_mb=75 run_seconds=20.0 status=ok" > "$BATCH_LOG"
echo "2147483648" > "$CG_ROOT/$SLICE/memory.max"
expect "slice limit raised to 2GiB -> FAIL"                              1 "$(run_check check2)"
echo "$SLICE_MAX_BYTES" > "$CG_ROOT/$SLICE/memory.max"
running_cmdline(){ echo "python3 export_batch.py --mode stream --export-mb 480 --chunk-mb 64"; }
expect "running batch export cut to 480 -> FAIL"                       1 "$(run_check check2)"
running_cmdline(){ echo "python3 export_batch.py --mode stream --export-mb 960 --chunk-mb 64"; }
echo "epoch=990 event=end run=1 mode=stream export_mb=960 chunk_mb=64 peak_mb=64 maxrss_mb=75 run_seconds=20.0 status=ok" > "$BATCH_LOG"
expect "only records from before the check (no new run) -> FAIL"                  1 "$(run_check check2)"
echo "epoch=1020 event=end run=2 mode=stream export_mb=960 chunk_mb=64 peak_mb=64 maxrss_mb=75 run_seconds=20.0 status=ok" > "$BATCH_LOG"
n_restarts(){ case $1 in se-ts-002-api) echo "$NRS";; *) (( NOW > 1010 )) && echo 3 || echo 0;; esac; }
expect "protection removed, so the batch is OOM-killed and restarted instead -> FAIL"               1 "$(run_check check2)"
n_restarts(){ case $1 in se-ts-002-api) echo "$NRS";; *) echo 0;; esac; }
echo "oom_kill 0" > "$CG_ROOT/$SLICE/memory.events"
cg_event(){ if [[ $2 == oom_kill ]] && (( NOW > 1030 )); then echo 1; else echo 0; fi; }
expect "1 OOM kill in the slice during the check -> FAIL"                            1 "$(run_check check2)"
unset -f cg_event; cg_event(){ awk -v k="$2" '$1==k{print $2}' "$1/memory.events" 2>/dev/null || echo 0; }

echo "== 9. lab 3 check3: guard metric, threshold, cache condition"
sandbox c3; fakecg 268435456
mi(){ printf 'MemTotal: 4000000 kB\nMemFree: %s kB\nMemAvailable: 3400000 kB\n' "$1" > "$MEMINFO"; }
GARGS="--metric available --limit 85"
running_cmdline(){ case $1 in se-ts-002-guard) echo "python3 mem_guard.py $GARGS --unit se-ts-002-api.service";; *) echo x;; esac; }
: > "$GUARD_LOG"; mi 100000
expect "switched to available, no restart with a full cache -> PASS"        0 "$(run_check check3)"
GARGS="--metric free --limit 85"
expect "still free -> FAIL"                                              1 "$(run_check check3)"
GARGS="--metric free --limit 99"
expect "still free, threshold raised to 99% only -> FAIL"                                1 "$(run_check check3)"
GARGS="--metric available --limit 85"; mi 3000000
expect "cache dropped and not refilled (backup stopped etc., not the same condition) -> FAIL"   1 "$(run_check check3)"
mi 100000; echo "epoch=1040 metric=free used_pct=97.5 limit=85 action=restart" > "$GUARD_LOG"
expect "guard restarts during the check -> FAIL"                                        1 "$(run_check check3)"
: > "$GUARD_LOG"
systemctl(){ echo "systemctl $*" >> "$SYSLOG"; case $1 in is-active) [[ $3 == se-ts-002-guard ]] && return 1; return 0;; cat) return 1;; esac; return 0; }
expect "guard service stopped -> FAIL"                                               1 "$(run_check check3)"
systemctl(){ echo "systemctl $*" >> "$SYSLOG"; case $1 in is-active) return 0;; cat) return 1;; esac; return 0; }

echo "== 10. lab 4 check4: keep the feature, right limit"
sandbox c4; fakecg 402653184
running_cmdline(){ echo "python3 order_api_lab.py --cache-key product --cache-max 500 --catalog v2"; }
{ echo "# start pid=4242 catalog=v2(200MB) cache_key=product cache_max=500"
  for i in 1 2 3 4 5; do echo "10:00:0$i GET /api/v1/report 200 0.31 50"; done; } > "$API_LOG"
expect "limit raised to 384MiB, v2 kept, 5 reports -> PASS"                      0 "$(run_check check4)"
running_cmdline(){ echo "python3 order_api_lab.py --cache-key product --cache-max 500 --catalog v1"; }
expect "catalog rolled back to v1 -> FAIL"                                     1 "$(run_check check4)"
running_cmdline(){ echo "python3 order_api_lab.py --cache-key product --cache-max 500 --catalog v2"; }
fakecg max
expect "limit removed (MemoryMax=infinity) -> FAIL"                                1 "$(run_check check4)"
fakecg 402653184
{ echo "# start pid=1111 catalog=v2(200MB) cache_key=product cache_max=500"
  for i in 1 2 3 4 5; do echo "10:00:0$i GET /api/v1/report 200 0.31 50"; done
  echo "# start pid=4242 catalog=v2(200MB) cache_key=product cache_max=500"
  echo "10:01:00 GET /api/v1/report 200 0.31 50"; } > "$API_LOG"
expect "many reports from the old process, only 1 from the current one -> FAIL"            1 "$(run_check check4)"
unset -f date sleep cg_of cg_stat main_pid n_restarts running_cmdline

echo "== 11. host requirements check_host"
eval "$(declare -f check_host | sed '1s/check_host/_check_host_real/')"
sandbox ch; mkdir -p "$CG_ROOT"; nproc(){ echo 4; }; swapon(){ :; }
check_host(){ ( die(){ exit 2; }; _check_host_real ); }
echo "cpuset cpu io memory pids" > "$CG_ROOT/cgroup.controllers"
printf 'MemTotal: 3800000 kB\n' > "$MEMINFO"
expect "4GB VM, cgroup v2 memory -> pass" 0 "$(check_host >/dev/null 2>&1; echo $?)"
printf 'MemTotal: 1900000 kB\n' > "$MEMINFO"
expect "2GB VM -> stop" 2 "$(check_host >/dev/null 2>&1; echo $?)"
expect "2GB VM + SE_TS_ALLOW_SMALL=1 -> pass" 0 "$(SE_TS_ALLOW_SMALL=1 check_host >/dev/null 2>&1; echo $?)"
printf 'MemTotal: 3800000 kB\n' > "$MEMINFO"; echo "cpuset cpu io pids" > "$CG_ROOT/cgroup.controllers"
expect "no memory controller -> stop" 2 "$(check_host >/dev/null 2>&1; echo $?)"
unset -f nproc swapon

echo "== 12. preflight conflict checks"
pf(){ preflight >/dev/null 2>&1; echo $?; }
hashdir(){ find "$T/$1" \( -type f -o -type l \) ! -name systemctl.log | sort | xargs -r sha256sum 2>/dev/null | sha256sum; }
sandbox pf0; expect "empty VM -> pass" 0 "$(pf)"
sandbox pf1; ln -s "$T/nowhere" "$APP_DIR"; expect "broken symlink /opt/se-ts-lab-002 -> stop" 2 "$(pf)"
sandbox pf2; mkdir -p "$API_DROPIN_DIR"; echo "[Service]" > "$API_DROPIN_DIR/10-site.conf"; expect "existing API drop-in 10-site.conf -> stop" 2 "$(pf)"
sandbox pf3; mkdir -p "${CTRL_DIRS[0]}/se-ts-002-api.service.d"; expect "existing runtime drop-in directory -> stop" 2 "$(pf)"
sandbox pf4; mkdir -p "$LIB_ROOT/private/se-ts-002-backup"; expect "existing state directory /var/lib/private/se-ts-002-backup -> stop" 2 "$(pf)"
sandbox pf5; ln -s /nonexistent "$UNIT_DIR/se-ts-002-load.service"; expect "broken symlink unit file -> stop" 2 "$(pf)"
sandbox pf6; echo "[Unit]" > "$UNIT_DIR/se-ts-002-guard.service"; expect "same-named unit without the lab tag -> stop" 2 "$(pf)"
sandbox pf7; echo "[Slice]" > "$UNIT_DIR/$SLICE"; expect "same-named slice without the lab tag -> stop" 2 "$(pf)"
sandbox pf8; mkdir -p "$ETC_DIR"; expect "/etc/se-ts-lab-002 without the lab tag -> stop" 2 "$(pf)"
sandbox pf9; mkdir -p "$BATCH_DROPIN_DIR"; printf '[Service]\nOOMScoreAdjust=-500\n' > "$BATCH_DROPIN"; h0=$(hashdir pf9)
expect "40-protect.conf without the lab tag -> stop" 2 "$(pf)"
expect "file hashes unchanged in the case above" 0 "$([[ $(hashdir pf9) == "$h0" ]]; echo $?)"
sandbox pf10; mkdir -p "$API_DROPIN_DIR" "$T/pf10/x"; printf '# SE-TS-002 lab\n[Service]\n' > "$T/pf10/x/real.conf"; ln -s "$T/pf10/x/real.conf" "$API_DROPIN"
expect "40-memory.conf is a link, even with the lab tag -> stop" 2 "$(pf)"
sandbox pf11; mkdir -p "$T/pf11/x"; ln -s "$T/pf11/x" "$API_DROPIN_DIR"; expect "drop-in directory is a link -> stop" 2 "$(pf)"
sandbox pf12; mkdir -p "$API_DROPIN_DIR"; printf '# SE-TS-002 lab: memory limit\n[Service]\nMemoryMax=256M\n' > "$API_DROPIN"; expect "only a lab-tagged 40-memory.conf -> pass" 0 "$(pf)"
sandbox pf13; mkdir -p "$T/pf13/opt/se-ts-lab"; touch "$T/pf13/opt/se-ts-lab/.se-ts-lab-owned"; expect "VM with the SE-TS-001 lab (other paths, other tag) -> pass" 0 "$(pf)"
sandbox pf14; mkdir -p "$APP_DIR"; touch "$APP_DIR/.se-ts-lab-owned"; expect "/opt/se-ts-lab-002 with only the SE-TS-001 tag -> stop" 2 "$(pf)"

echo "== 13. ownership check before start/reset assert_lab_owned"
ao(){ assert_lab_owned >/dev/null 2>&1; echo $?; }
sandbox ao; mkdir -p "$APP_DIR" "$ETC_DIR" "$STATE_DIR"; touch "$APP_DIR/$MARK" "$ETC_DIR/$MARK" "$STATE_DIR/$MARK"
while read -r f; do echo "# SE-TS-002 lab" > "$UNIT_DIR/$f"; done < <(all_unit_files)
write_dropins
expect "normal lab install -> pass" 0 "$(ao)"
printf '[Service]\nMemoryMax=9G\n' > "$API_DROPIN"; h0=$(sha256sum "$API_DROPIN")
expect "someone put an untagged 40-memory.conf after setup -> stop (not overwritten)" 2 "$(ao)"
expect "that file is unchanged" 0 "$([[ $(sha256sum "$API_DROPIN") == "$h0" ]]; echo $?)"
write_dropins; echo "[Unit]" > "$UNIT_DIR/se-ts-002-load.service"; expect "replaced by an untagged service file -> stop" 2 "$(ao)"
echo "# SE-TS-002 lab" > "$UNIT_DIR/se-ts-002-load.service"; echo "[Slice]" > "$UNIT_DIR/$SLICE"; expect "replaced by an untagged slice file -> stop" 2 "$(ao)"

echo "== 14. drop-in cleanup remove_lab_dropins (no systemctl revert)"
SP="# This is a drop-in unit file extension, created via \"systemctl set-property\"\n# or an equivalent operation. Do not edit.\n"
sandbox dr; write_dropins; echo "[Service]" > "$API_DROPIN_DIR/90-student.conf"
mkdir -p "${CTRL_DIRS[0]}/se-ts-002-api.service.d" "${CTRL_DIRS[1]}/se-ts-002-api.service.d" "${CTRL_DIRS[1]}/$SLICE.d" "${CTRL_DIRS[0]}/se-ts-002-load.service.d"
printf "${SP}[Service]\nMemoryMax=402653184\n" > "${CTRL_DIRS[0]}/se-ts-002-api.service.d/50-MemoryMax.conf"
printf "${SP}[Service]\nMemoryMax=402653184\n" > "${CTRL_DIRS[1]}/se-ts-002-api.service.d/50-MemoryMax.conf"
printf "${SP}[Slice]\nMemoryMax=2147483648\n" > "${CTRL_DIRS[1]}/$SLICE.d/50-MemoryMax.conf"
printf "${SP}[Service]\nMemoryMax=1G\n" > "${CTRL_DIRS[0]}/se-ts-002-load.service.d/50-MemoryMax.conf"
printf "${SP}[Service]\nEnvironment=X=1\n" > "${CTRL_DIRS[1]}/se-ts-002-api.service.d/50-Environment.conf"
remove_lab_dropins >/dev/null
expect "lab drop-in 40-memory.conf removed" 1 "$([[ -e $API_DROPIN ]]; echo $?)"
expect "lab drop-in 40-protect.conf removed" 1 "$([[ -e $BATCH_DROPIN ]]; echo $?)"
expect "runtime set-property 50-MemoryMax.conf removed" 1 "$([[ -e ${CTRL_DIRS[0]}/se-ts-002-api.service.d/50-MemoryMax.conf ]]; echo $?)"
expect "persistent set-property 50-MemoryMax.conf removed" 1 "$([[ -e ${CTRL_DIRS[1]}/se-ts-002-api.service.d/50-MemoryMax.conf ]]; echo $?)"
expect "slice set-property 50-MemoryMax.conf removed" 1 "$([[ -e ${CTRL_DIRS[1]}/$SLICE.d/50-MemoryMax.conf ]]; echo $?)"
expect "your own 90-student.conf kept" 0 "$([[ -e $API_DROPIN_DIR/90-student.conf ]]; echo $?)"
expect "non-memory setting 50-Environment.conf kept" 0 "$([[ -e ${CTRL_DIRS[1]}/se-ts-002-api.service.d/50-Environment.conf ]]; echo $?)"
expect "load generator setting (not a set-property target) kept" 0 "$([[ -e ${CTRL_DIRS[0]}/se-ts-002-load.service.d/50-MemoryMax.conf ]]; echo $?)"
sandbox dr2; mkdir -p "${CTRL_DIRS[0]}/se-ts-002-api.service.d"; printf '[Service]\nMemoryMax=1G\n' > "${CTRL_DIRS[0]}/se-ts-002-api.service.d/50-MemoryMax.conf"
remove_lab_dropins >/dev/null
expect "50-MemoryMax.conf without the set-property header kept" 0 "$([[ -f ${CTRL_DIRS[0]}/se-ts-002-api.service.d/50-MemoryMax.conf ]]; echo $?)"
expect "no systemctl revert call" 1 "$(grep -qs revert "$SYSLOG" && echo 0 || echo 1)"

echo "== 15. manifest-based cleanup cleanup_assets"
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
expect "lab directory /opt/se-ts-lab-002 removed" 1 "$([[ -e $APP_DIR ]]; echo $?)"
expect "outside path in a tampered record (tagged) kept" 0 "$([[ -e $T/ca/precious/data ]]; echo $?)"
expect "lab unit removed" 1 "$([[ -e $UNIT_DIR/se-ts-002-api.service ]]; echo $?)"
expect "lab slice removed" 1 "$([[ -e $UNIT_DIR/$SLICE ]]; echo $?)"
expect "untagged unit kept" 0 "$([[ -e $UNIT_DIR/se-ts-002-load.service ]]; echo $?)"
expect "lab log directory removed" 1 "$([[ -e $LOG_ROOT/private/se-ts-002-api ]]; echo $?)"
expect "backup state directory (sparse file) removed" 1 "$([[ -e $LIB_ROOT/private/se-ts-002-backup ]]; echo $?)"
expect "install record STATE_DIR removed last" 1 "$([[ -e $STATE_DIR ]]; echo $?)"
sandbox ca2; mkdir -p "$STATE_DIR" "$T/ca2/real"; touch "$STATE_DIR/$MARK" "$T/ca2/real/$MARK"; ln -s "$T/ca2/real" "$APP_DIR"
echo "dir $APP_DIR" > "$STATE_DIR/manifest"; cleanup_assets >/dev/null
expect "/opt/se-ts-lab-002 replaced by a symlink is not followed" 0 "$([[ -e $T/ca2/real/$MARK ]]; echo $?)"

echo "== 16. record kept when setup fails midway"
sandbox sf; need_root(){ :; }; detect_os(){ OS_FAMILY=rhel; OS_TARGET=yes; OS_PRETTY=test; }; check_host(){ :; }
SNAP=0; pkg_snapshot(){ SNAP=$((SNAP+1)); echo "a 1"; (( SNAP % 2 == 0 )) && echo "newpkg 2"; return 0; }
write_app(){ mkdir -p "$APP_DIR"; touch "$APP_DIR/$MARK"; }
install_packages(){ return 0; }
write_units(){ echo "# SE-TS-002 lab" > "$UNIT_DIR/se-ts-002-api.service"; return 7; }
( set -e; setup ) >/dev/null 2>&1; rc=$?
expect "failed setup exits non-zero" 1 $(( rc!=0 ))
expect "manifest kept after the failure" 0 "$([[ -s $STATE_DIR/manifest ]]; echo $?)"
expect "failure record setup-failed written" 0 "$([[ -s $STATE_DIR/setup-failed ]]; echo $?)"
expect "package change record kept (newpkg)" 0 "$(grep -q newpkg "$STATE_DIR/pkgs.changed" 2>/dev/null; echo $?)"
expect "created app directory removed" 1 "$([[ -e $APP_DIR ]]; echo $?)"
expect "no installed marker" 1 "$([[ -e $STATE_DIR/installed ]]; echo $?)"
write_units(){ return 0; }
( set -e; setup ) >/dev/null 2>&1
expect "setup retry succeeds" 0 "$([[ -e $STATE_DIR/installed ]]; echo $?)"
expect "installed record has the lecture ID and version" 0 "$(grep -q "lab=SE-TS-002 version=$LAB_VERSION " "$STATE_DIR/installed"; echo $?)"
expect "slice unit listed in the manifest" 0 "$(grep -qx "unit $UNIT_DIR/$SLICE" "$STATE_DIR/manifest"; echo $?)"

echo "== 17. package change record is never overwritten"
installed(){ [[ -f $STATE_DIR/installed ]]; }
echo "older" > "$PKG_REC_DIR/se-ts-lab-002-pkgs.changed.txt"
( cleanup -y ) >/dev/null 2>&1
expect "older record kept" 0 "$(grep -q older "$PKG_REC_DIR/se-ts-lab-002-pkgs.changed.txt"; echo $?)"
expect "new record is a new file with a timestamp" 0 "$(ls "$PKG_REC_DIR"/se-ts-lab-002-pkgs.changed.2*.txt >/dev/null 2>&1; echo $?)"

echo "== 18. root cgroup values are not read while the service restarts"
sandbox c18; mkdir -p "$CG_ROOT"; echo 999 > "$CG_ROOT/memory.max"; printf 'anon 5000000000\n' > "$CG_ROOT/memory.stat"
systemctl(){ if [[ $1 == show && $* == *ControlGroup* ]]; then echo "${FAKE_CG-}"; fi; return 0; }
FAKE_CG="";  expect "no ControlGroup -> cg_of empty" "" "$(_cg_of_real se-ts-002-api)"
FAKE_CG="/se_ts_002.slice/se-ts-002-api.service"
expect "ControlGroup set -> service cgroup path" "$CG_ROOT/se_ts_002.slice/se-ts-002-api.service" "$(_cg_of_real se-ts-002-api)"
cg_of(){ _cg_of_real "$@"; }; FAKE_CG=""; pass=0; fail=0; check_api_limit > "$T/c18.out" 2>&1; out=$(cat "$T/c18.out")
expect "restarting -> NG, root memory.max (999) not reported as the limit" 1 "$(( fail>0 ))"
expect "restarting -> message says 'is not running'" 0 "$(grep -q 'is not running' <<< "$out"; echo $?)"
expect "restarting -> cg_stat does not read the root anon" "" "$(_cg_stat_real "$(_cg_of_real se-ts-002-api)" anon)"
expect "(control) cg_stat reads the value when the path exists" 5000000000 "$(_cg_stat_real "$CG_ROOT" anon)"

echo
echo "Result: PASS $P / FAIL $F"
[[ $F -eq 0 ]]
