#!/usr/bin/env bash
# SE-TS-003 lab.sh unit tests (run in a temp directory, no root, systemd or VM needed)
# Usage: bash lab/tests/test_lab.sh [path to lab.sh]
# Rule: test each judge function at its boundaries and against "a fix that only hides the symptom but passes" (false PASS).
set -u
LABSH="$(readlink -f "${1:-$(dirname "$0")/../lab.sh}")"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
P=0; F=0
t_ok(){ echo "  PASS  $*"; P=$((P+1)); }
t_ng(){ echo "  FAIL  $*"; F=$((F+1)); }
expect(){ if [[ $2 == "$3" ]]; then t_ok "$1"; else t_ng "$1 (expected $2, got $3)"; fi; }

echo "== 0. version strings and lecture ID"
hv=$(sed -n 's/^# Version: \(en-[0-9.]*\) .*/\1/p' "$LABSH")
lv=$(sed -n 's/^LAB_VERSION="\(en-[0-9.]*\)"$/\1/p' "$LABSH")
expect "header version ($hv) equals LAB_VERSION ($lv)" 0 "$([[ -n $hv && $hv == "$lv" ]]; echo $?)"
expect "no other lecture ID (SE-TS-001/002) in lab.sh" 1 "$(grep -qE 'SE-TS-00[12]|se-ts-lab-00[12]|se_ts_002' "$LABSH"; echo $?)"
CL="$(dirname "$LABSH")/cleanup.sh"
expect "cleanup.sh is for SE-TS-003" 0 "$(grep -q 'SE-TS-003' "$CL" 2>/dev/null; echo $?)"
expect "no Korean text left in lab.sh" 1 "$(LC_ALL=C grep -qP '[\xEA-\xED][\x80-\xBF][\x80-\xBF]' "$LABSH"; echo $?)"

# shellcheck disable=SC1090
source "$LABSH"
set +e +u
c_red(){ echo "    | $*"; }; c_ylw(){ echo "    | $*"; }; c_grn(){ :; }; info(){ :; }

echo "== 1. load judge judge_load_line (target 20/s, p99 goal ${P99_MAX}s, slowest ${MAX_MAX}s)"
L(){ # target offered sent ok error timeout skipped inflight p99 max slow1s
  echo "epoch=1 window_s=10.0 target_rps=$1 offered=$2 sent=$3 ok=$4 error=$5 timeout=$6 skipped=$7 inflight=$8 p50_s=0.013 p95_s=0.020 p99_s=$9 max_s=${10} slow1s=${11}"; }
j(){ [[ $(judge_load_line "$1" 20) == OK* ]] && echo 0 || echo 1; }
expect "normal: 200 sent, 200 ok, p99 0.03 s -> PASS"              0 "$(j "$(L 20 200 200 200 0 0 0 0 0.030 0.045 0)")"
expect "boundary: p99 exactly 0.5 s, max 1.0 s -> PASS"            0 "$(j "$(L 20 200 200 200 0 0 0 0 0.500 1.000 0)")"
expect "p99 0.501 s -> FAIL"                                       1 "$(j "$(L 20 200 200 200 0 0 0 0 0.501 0.600 0)")"
expect "one request at 1.2 s (p99 fine) -> FAIL"                   1 "$(j "$(L 20 200 200 200 0 0 0 0 0.040 1.200 1)")"
expect "slowest 1.01 s but slow1s field 0 -> FAIL (max wins)"      1 "$(j "$(L 20 200 200 200 0 0 0 0 0.040 1.010 0)")"
expect "one error -> FAIL"                                         1 "$(j "$(L 20 200 200 199 1 0 0 0 0.030 0.040 0)")"
expect "one timeout -> FAIL"                                       1 "$(j "$(L 20 200 200 199 0 1 0 0 0.030 0.040 0)")"
expect "logged target 5/s (lab value 20/s) -> FAIL"                1 "$(j "$(L 5 50 50 50 0 0 0 0 0.030 0.040 0)")"
expect "only 150 due in 10 s (below target rate) -> FAIL"          1 "$(j "$(L 20 150 150 150 0 0 0 0 0.030 0.040 0)")"
expect "5% not sent (backlog) -> FAIL"                             1 "$(j "$(L 20 200 190 190 0 0 10 0 0.030 0.040 0)")"
expect "25 responses still waiting (>20) -> FAIL"                  1 "$(j "$(L 20 200 200 175 0 0 0 25 0.030 0.040 0)")"
expect "30 s window -> FAIL"                                       1 "$(j "$(L 20 600 600 600 0 0 0 0 0.030 0.040 0 | sed 's/window_s=10.0/window_s=30.0/')")"
expect "missing field (no p99_s) -> FAIL"                          1 "$(j "$(L 20 200 200 200 0 0 0 0 0.030 0.040 0 | sed 's/ p99_s=[0-9.]*//')")"
expect "empty line -> FAIL"                                        1 "$(j "")"
P99_MAX=0.2 expect "env P99_MAX=0.2 makes p99 0.3 fail"           1 "$(P99_MAX=0.2; j "$(L 20 200 200 200 0 0 0 0 0.300 0.400 0)")"

echo "== 2. backup judge judge_backup_line (144MB, within 110 s)"
B(){ echo "epoch=1 event=end src=/srv/se-ts-lab-003/catalog dest=$1 archive_mb=$2 run_seconds=$3 status=$4"; }
jb(){ [[ $(judge_backup_line "$1" 144 110) == OK* ]] && echo 0 || echo 1; }
expect "normal: 144MB in 52 s ok -> PASS"                          0 "$(jb "$(B /srv/se-ts-lab-003/backup 144 52.3 ok)")"
expect "boundary: 110.0 s -> PASS"                                 0 "$(jb "$(B /srv/se-ts-lab-003/backup 144 110.0 ok)")"
expect "110.1 s (next run would overlap) -> FAIL"                  1 "$(jb "$(B /srv/se-ts-lab-003/backup 144 110.1 ok)")"
expect "archive 20MB (backed up less data) -> FAIL"                1 "$(jb "$(B /srv/se-ts-lab-003/backup 20 5.0 ok)")"
expect "status=fail -> FAIL"                                       1 "$(jb "$(B /srv/se-ts-lab-003/backup 144 40 fail)")"
expect "start line, not end -> FAIL"                               1 "$(jb "epoch=1 event=start src=x dest=y pid=1")"
expect "missing run_seconds -> FAIL"                               1 "$(jb "epoch=1 event=end dest=y archive_mb=144 status=ok")"
expect "archive on another disk is fine if complete -> PASS"       0 "$(jb "$(B /var/tmp/backup 144 60 ok)")"

echo "== 3. memory limits judge_memory_limits (need 360MiB)"
NEED=$((360 * 1048576))
jm(){ [[ $(judge_memory_limits "$1" "$2" "$NEED") == OK* ]] && echo 0 || echo 1; }
expect "high 512MiB, max 768MiB -> PASS"                           0 "$(jm $((512*1048576)) $((768*1048576)))"
expect "high max (none), max 768MiB -> PASS"                       0 "$(jm max $((768*1048576)))"
expect "boundary: high exactly 360MiB -> PASS"                     0 "$(jm $NEED $((768*1048576)))"
expect "high 200MiB (lab start) -> FAIL"                           1 "$(jm $((200*1048576)) $((768*1048576)))"
expect "high 359MiB -> FAIL"                                       1 "$(jm $((359*1048576)) $((768*1048576)))"
expect "both max (no limit at all) -> FAIL"                        1 "$(jm max max)"
expect "high fine but max removed -> FAIL"                         1 "$(jm $((512*1048576)) max)"
expect "unreadable values -> FAIL"                                 1 "$(jm "" "")"

echo "== 4. small helpers"
expect "to_bytes 512M"                                             536870912 "$(to_bytes 512M)"
expect "to_bytes 1G"                                               1073741824 "$(to_bytes 1G)"
expect "to_bytes infinity"                                         max "$(to_bytes infinity)"
expect "to_bytes junk is empty"                                    "" "$(to_bytes 12X)"
expect "mib of 268435456"                                          256MiB "$(mib 268435456)"
expect "majflt_rate 100 -> 700 in 30 s"                            20.0 "$(majflt_rate 100 700 30)"
expect "majflt_rate with 0 s does not divide by zero"              600.0 "$(majflt_rate 100 700 0)"
expect "tier_of_ns standard"                                       standard "$(tier_of_ns "$TIER_NS_standard")"
expect "tier_of_ns economy"                                        economy "$(tier_of_ns "$TIER_NS_economy")"
expect "tier_of_ns premium"                                        premium "$(tier_of_ns "$TIER_NS_premium")"
expect "tier_of_ns unknown value is empty"                         "" "$(tier_of_ns 1234)"
expect "tier_ns standard"                                          "$TIER_NS_standard" "$(tier_ns standard)"
expect "tier_ns unknown is empty"                                  "" "$(tier_ns gold)"
expect "tiers are ordered: premium < standard < economy"           0 "$([[ $TIER_NS_premium -lt $TIER_NS_standard && $TIER_NS_standard -lt $TIER_NS_economy ]]; echo $?)"

echo "== 5. setprop_file: only set-property files with memory/IO/CPU keys are removed by reset"
mkdir -p "$T/sp"
printf '# This is a drop-in unit file extension, created via "systemctl set-property"\n[Service]\nMemoryHigh=512M\n' > "$T/sp/a.conf"
printf '# This is a drop-in unit file extension, created via "systemctl set-property"\n[Service]\nIOReadBandwidthMax=/srv 6M\n' > "$T/sp/b.conf"
printf '# This is a drop-in unit file extension, created via "systemctl set-property"\n[Service]\nExecStart=/bin/evil\n' > "$T/sp/c.conf"
printf '[Service]\nMemoryHigh=512M\n' > "$T/sp/d.conf"
ln -s "$T/sp/a.conf" "$T/sp/e.conf"
expect "set-property MemoryHigh file -> removable"                 0 "$(setprop_file "$T/sp/a.conf"; echo $?)"
expect "set-property IO file -> removable"                         0 "$(setprop_file "$T/sp/b.conf"; echo $?)"
expect "set-property file with ExecStart -> keep"                  1 "$(setprop_file "$T/sp/c.conf"; echo $?)"
expect "file without set-property header -> keep"                  1 "$(setprop_file "$T/sp/d.conf"; echo $?)"
expect "symlink -> keep"                                           1 "$(setprop_file "$T/sp/e.conf"; echo $?)"

echo "== 6. lab_owned_file"
printf '# SE-TS-003 lab: x\n[Service]\n' > "$T/sp/own.conf"; printf '[Service]\n' > "$T/sp/other.conf"
expect "file with lab tag -> owned"                                0 "$(LAB_TAG="SE-TS-003 lab"; lab_owned_file "$T/sp/own.conf"; echo $?)"
expect "file without lab tag -> not owned"                         1 "$(lab_owned_file "$T/sp/other.conf"; echo $?)"
expect "missing file -> not owned"                                 1 "$(lab_owned_file "$T/sp/none.conf"; echo $?)"

echo "== 7. lab.sh structure"
expect "check1 starts a backup run itself"                         0 "$(declare -f check1 | grep -q 'systemctl start --no-block se-ts-003-backup.service'; echo $?)"
expect "check2 fails the economy tier"                             0 "$(declare -f check2 | grep -q 'check_tier "standard premium"'; echo $?)"
expect "check3 needs the lab swap to stay on"                      0 "$(declare -f check3 | grep -q 'SWAPFILE'; echo $?)"
expect "check4 needs audit mode batch"                             0 "$(declare -f check4 | grep -q 'check_audit batch'; echo $?)"
expect "every check reads the load windows"                        4 "$(for k in 1 2 3 4; do declare -f check$k; done | grep -c 'check_load_health')"
expect "reset turns the lab swap off"                              0 "$(declare -f prepare_baseline | grep -q 'swap_off'; echo $?)"
expect "reset puts the tier back to standard"                      0 "$(declare -f prepare_baseline | grep -q 'vol_set_tier standard'; echo $?)"
expect "cleanup unloads the emulated disk"                         0 "$(declare -f cleanup_assets | grep -q 'vol_down'; echo $?)"
expect "app keeps fsync on the order journal"                      0 "$(grep -q 'os.fsync(FD\["journal"\])' "$LABSH"; echo $?)"

echo
echo "Result: PASS $P / FAIL $F"
[[ $F -eq 0 ]]
