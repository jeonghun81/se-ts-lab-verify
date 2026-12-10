#!/usr/bin/env bash
# SE-TS-004 lab.sh unit tests (run in a temp directory, no root, systemd or VM needed)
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
expect "no other lecture ID (SE-TS-001/002/003) in lab.sh" 1 "$(grep -qE 'SE-TS-00[123]|se-ts-lab-00[123]|se-ts-00[123]-' "$LABSH"; echo $?)"
CL="$(dirname "$LABSH")/cleanup.sh"
expect "cleanup.sh is for SE-TS-004" 0 "$(grep -q 'SE-TS-004' "$CL" 2>/dev/null; echo $?)"
expect "no Korean text left in lab.sh" 1 "$(LC_ALL=C grep -qP '[\xEA-\xED][\x80-\xBF][\x80-\xBF]' "$LABSH"; echo $?)"
expect "every embedded file slot was filled" 1 "$(grep -q '^@@' "$LABSH"; echo $?)"

# shellcheck disable=SC1090
source "$LABSH"
set +e +u
c_red(){ echo "    | $*"; }; c_ylw(){ echo "    | $*"; }; c_grn(){ :; }; info(){ :; }

echo "== 1. load judge judge_load_line (target 10/s)"
L(){ # target offered sent ok nospace lost error timeout skipped inflight max
  echo "epoch=1 window_s=10.0 target_rps=$1 offered=$2 sent=$3 ok=$4 nospace=$5 lost=$6 error=$7 timeout=$8 skipped=$9 inflight=${10} p99_s=0.020 max_s=${11}"; }
j(){ [[ $(judge_load_line "$1" 10) == OK* ]] && echo 0 || echo 1; }
expect "normal: 100 sent, 100 ok -> PASS"                          0 "$(j "$(L 10 100 100 100 0 0 0 0 0 0 0.05)")"
expect "one 507 (no space) -> FAIL"                                1 "$(j "$(L 10 100 100 99 1 0 0 0 0 0 0.05)")"
expect "one 401 (session lost) -> FAIL"                            1 "$(j "$(L 10 100 100 99 0 1 0 0 0 0 0.05)")"
expect "one other error -> FAIL"                                   1 "$(j "$(L 10 100 100 99 0 0 1 0 0 0 0.05)")"
expect "one timeout -> FAIL"                                       1 "$(j "$(L 10 100 100 99 0 0 0 1 0 0 0.05)")"
expect "boundary: slowest exactly 2 s -> PASS"                     0 "$(j "$(L 10 100 100 100 0 0 0 0 0 0 2.000)")"
expect "slowest 2.01 s -> FAIL"                                    1 "$(j "$(L 10 100 100 100 0 0 0 0 0 0 2.010)")"
expect "logged target 2/s (lab value 10/s) -> FAIL"                1 "$(j "$(L 2 20 20 20 0 0 0 0 0 0 0.05)")"
expect "only 80 due in 10 s (below target rate) -> FAIL"           1 "$(j "$(L 10 80 80 80 0 0 0 0 0 0 0.05)")"
expect "5% not sent (backlog) -> FAIL"                             1 "$(j "$(L 10 100 95 95 0 0 0 0 5 0 0.05)")"
expect "10 of 100 never finished -> FAIL"                          1 "$(j "$(L 10 100 100 90 0 0 0 0 0 10 0.05)")"
expect "30 s window -> FAIL"                                       1 "$(j "$(L 10 300 300 300 0 0 0 0 0 0 0.05 | sed 's/window_s=10.0/window_s=30.0/')")"
expect "missing field (no nospace) -> FAIL"                        1 "$(j "$(L 10 100 100 100 0 0 0 0 0 0 0.05 | sed 's/ nospace=[0-9]*//')")"
expect "empty line -> FAIL"                                        1 "$(j "")"

echo "== 2. free space judge_space (goal 30%)"
js(){ [[ $(judge_space "$1" "$2" 30) == OK* ]] && echo 0 || echo 1; }
expect "70% free -> PASS"                                          0 "$(js 43000 61000)"
expect "boundary: exactly 30% -> PASS"                             0 "$(js 30 100)"
expect "29.9% -> FAIL"                                             1 "$(js 299 1000)"
expect "0 free for users (only root reserve left) -> FAIL"         1 "$(js 0 61000)"
expect "unreadable numbers -> FAIL"                                1 "$(js "" 61000)"
expect "total 0 -> FAIL"                                           1 "$(js 0 0)"

echo "== 3. inode judge judge_inodes (goal 70% used or less)"
ji(){ [[ $(judge_inodes "$1" "$2" 70) == OK* ]] && echo 0 || echo 1; }
expect "20% used -> PASS"                                          0 "$(ji 3277 4096)"
expect "boundary: exactly 70% used -> PASS"                        0 "$(ji 30 100)"
expect "71% used -> FAIL"                                          1 "$(ji 29 100)"
expect "100% used (0 free) -> FAIL"                                1 "$(ji 0 4096)"
expect "unreadable numbers -> FAIL"                                1 "$(ji x 4096)"

echo "== 4. sweeper settings judge_sweeper_env"
W=/srv/se-ts-lab-004/sessions
jw(){ [[ $(judge_sweeper_env "$1" "$2" "$W") == OK* ]] && echo 0 || echo 1; }
expect "right dir, TTL 20 -> PASS"                                 0 "$(jw $W 20)"
expect "right dir with a trailing slash -> PASS"                   0 "$(jw $W/ 20)"
expect "old path (session, singular) -> FAIL"                      1 "$(jw /srv/se-ts-lab-004/session 20)"
expect "empty dir -> FAIL"                                         1 "$(jw "" 20)"
expect "TTL 0 (would log out everyone) -> FAIL"                    1 "$(jw $W 0)"
expect "TTL 19, shorter than the session lifetime -> FAIL"         1 "$(jw $W 19)"
expect "TTL 1440 (one day) -> PASS"                                0 "$(jw $W 1440)"
expect "TTL 1441 -> FAIL"                                          1 "$(jw $W 1441)"
expect "TTL not a number (20m) -> FAIL"                            1 "$(jw $W 20m)"

echo "== 5. deleted-but-open judge judge_deleted (volume /srv/se-ts-lab-004, over 1024 KiB)"
V=/srv/se-ts-lab-004
jd(){ [[ $(printf '%s\n' "$@" | judge_deleted "$V" 1024) == OK* ]] && echo 0 || echo 1; }
expect "nothing open -> PASS"                                      0 "$(jd "")"
expect "220 MiB deleted api.log held -> FAIL"                      1 "$(jd "812/fd/3 230686720 $V/logs/api.log (deleted)")"
expect "deleted api.log.1 after a rotation -> FAIL"                1 "$(jd "812/fd/3 41943040 $V/logs/api.log.1 (deleted)")"
expect "truncated to 0 but still open (size 0) -> PASS here (log fd checked elsewhere)" 0 "$(jd "812/fd/3 0 $V/logs/api.log (deleted)")"
expect "boundary: exactly 1024 KiB -> PASS"                        0 "$(jd "812/fd/3 1048576 $V/logs/api.log (deleted)")"
expect "deleted file on another file system -> PASS"               0 "$(jd "812/fd/3 230686720 /var/log/other.log (deleted)")"
expect "similar prefix /srv/se-ts-lab-0045 -> PASS"                0 "$(jd "812/fd/3 230686720 /srv/se-ts-lab-0045/x (deleted)")"
expect "file on the volume that is not deleted -> PASS"            0 "$(jd "812/fd/3 230686720 $V/logs/api.log")"
r=$(printf '%s\n' "812/fd/3 230686720 $V/logs/api.log (deleted)" | judge_deleted "$V" 1024)
expect "message names the pid"                                     0 "$([[ $r == *"pid 812"* ]]; echo $?)"

echo "== 6. static checks on the scenarios and fixes"
expect "lab 1 deletes the big log after the API opened it"          0 "$(awk '/^    1\)/,/;;/' "$LABSH" | tr '\n' ' ' | grep -q 'start_services.*rm -f "\$API_LOG"'; echo $?)"
expect "lab 2 points the sweeper at the old path"                   0 "$(awk '/^    2\)/,/;;/' "$LABSH" | grep -q 'write_sweeper_env "\$VOL_MNT/session"'; echo $?)"
expect "lab 3 fills the volume as the lab user (not root)"          0 "$(awk '/^    3\)/,/;;/' "$LABSH" | grep -q 'runuser -u "\$LAB_USER" .* blob'; echo $?)"
expect "lab 4 config has no postrotate and no copytruncate"         1 "$(sed -n '/^write_logrotate_conf/,/^}/p' "$LABSH" | grep -qE 'postrotate|copytruncate'; echo $?)"
expect "the API reload sends SIGHUP"                                0 "$(grep -q 'ExecReload=/bin/kill -HUP' "$LABSH"; echo $?)"
expect "the API reopens its log on SIGHUP"                          0 "$(grep -q 'signal.signal(signal.SIGHUP, LOG.hup)' "$LABSH"; echo $?)"
expect "the API opens its log in append mode"                       0 "$(grep -q 'os.O_APPEND' "$LABSH"; echo $?)"
expect "check 4 runs a real rotation"                               0 "$(sed -n '/^check4()/,/^}/p' "$LABSH" | grep -q 'logrotate -f'; echo $?)"
expect "reserved blocks and documents are checked in every lab"     0 "$(sed -n '/^check_basics()/,/^}/p' "$LABSH" | grep -q 'Reserved block count' && sed -n '/^check_basics()/,/^}/p' "$LABSH" | grep -q 'archive_sig'; echo $?)"

echo "== 7. sweeper script on a temp directory"
S=$T/sess; mkdir -p "$S" "$T/logs"
for i in 1 2 3; do echo x > "$S/sess_old$i"; touch -d '-2 days' "$S/sess_old$i"; done
echo x > "$S/sess_new1"; echo x > "$S/other_file"; touch -d '-2 days' "$S/other_file"
SW=$T/sweeper.sh; sed -n "/cat > \"\$APP_DIR\/session_sweeper.sh\" <<'SHEOF'/,/^SHEOF/p" "$LABSH" | sed '1d;$d' > "$SW"
LOGS_DIRECTORY=$T/logs SESSION_DIR=$S SESSION_TTL_MIN=20 bash "$SW"; rc=$?
expect "sweeper exit 0 on a good dir"                              0 "$rc"
expect "expired sessions deleted (3)"                              0 "$(ls "$S"/sess_old* >/dev/null 2>&1; [[ $? -ne 0 ]]; echo $?)"
expect "fresh session kept"                                        0 "$([[ -f $S/sess_new1 ]]; echo $?)"
expect "non-session file kept"                                     0 "$([[ -f $S/other_file ]]; echo $?)"
expect "log line says deleted=3 status=ok"                         0 "$(tail -1 "$T/logs/sweeper.log" | grep -q 'deleted=3 left=1 status=ok'; echo $?)"
LOGS_DIRECTORY=$T/logs SESSION_DIR=$T/missing SESSION_TTL_MIN=20 bash "$SW" 2>/dev/null; rc=$?
expect "sweeper exit 1 when the dir is missing"                    1 "$rc"
expect "log line says status=error"                                0 "$(tail -1 "$T/logs/sweeper.log" | grep -q 'status=error'; echo $?)"

echo
echo "Result: PASS $P / FAIL $F"
[[ $F -eq 0 ]]
