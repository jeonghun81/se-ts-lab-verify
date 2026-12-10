#!/usr/bin/env bash
# SE-TS-005 lab.sh unit tests (run in a temp directory, no root, systemd or VM needed)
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
expect "no other lecture ID (SE-TS-001..004) in lab.sh" 1 "$(grep -qE 'SE-TS-00[1-4]|se-ts-lab-00[1-4]|se-ts-00[1-4]-' "$LABSH"; echo $?)"
CL="$(dirname "$LABSH")/cleanup.sh"
expect "cleanup.sh is for SE-TS-005" 0 "$(grep -q 'SE-TS-005' "$CL" 2>/dev/null; echo $?)"
expect "no Korean text left in lab.sh" 1 "$(LC_ALL=C grep -qP '[\xEA-\xED][\x80-\xBF][\x80-\xBF]' "$LABSH"; echo $?)"
expect "every embedded file slot was filled" 1 "$(grep -q '^@@' "$LABSH"; echo $?)"
expect "lab never flushes the whole nft ruleset" 1 "$(grep -q 'flush ruleset' "$LABSH"; echo $?)"
expect "lab never stops firewalld or ufw" 1 "$(grep -qE 'systemctl (stop|disable) (firewalld|ufw)|ufw disable' "$LABSH"; echo $?)"

# shellcheck disable=SC1090
source "$LABSH"
set +e +u
c_red(){ echo "    | $*"; }; c_ylw(){ echo "    | $*"; }; c_grn(){ :; }; info(){ :; }

echo "== 1. load judge judge_load_line (target 10/s, p99 0.5 s, slowest 1.0 s)"
L(){ # target offered sent ok 502 504 error timeout skipped inflight p99 max
  echo "epoch=1 window_s=10.0 target_rps=$1 offered=$2 sent=$3 ok=$4 bad_gateway=$5 gateway_timeout=$6 error=$7 timeout=$8 skipped=$9 inflight=${10} p99_s=${11} max_s=${12}"; }
j(){ [[ $(judge_load_line "$1" 10) == OK* ]] && echo 0 || echo 1; }
expect "normal: 100 sent, 100 ok, p99 0.05 -> PASS"                0 "$(j "$(L 10 100 100 100 0 0 0 0 0 0 0.050 0.09)")"
expect "one 502 -> FAIL"                                           1 "$(j "$(L 10 100 100 99 1 0 0 0 0 0 0.050 0.09)")"
expect "one 504 -> FAIL"                                           1 "$(j "$(L 10 100 100 99 0 1 0 0 0 0 0.050 0.09)")"
expect "one other error -> FAIL"                                   1 "$(j "$(L 10 100 100 99 0 0 1 0 0 0 0.050 0.09)")"
expect "one client timeout -> FAIL"                                1 "$(j "$(L 10 100 100 99 0 0 0 1 0 0 0.050 0.09)")"
expect "boundary: p99 exactly 0.5 s -> PASS"                       0 "$(j "$(L 10 100 100 100 0 0 0 0 0 0 0.500 0.60)")"
expect "p99 0.51 s -> FAIL"                                        1 "$(j "$(L 10 100 100 100 0 0 0 0 0 0 0.510 0.60)")"
expect "boundary: slowest exactly 1.0 s -> PASS"                   0 "$(j "$(L 10 100 100 100 0 0 0 0 0 0 0.100 1.000)")"
expect "slowest 1.01 s (one slow catalog) -> FAIL"                 1 "$(j "$(L 10 100 100 100 0 0 0 0 0 0 0.100 1.010)")"
expect "slowest 3.0 s (connect timeout) -> FAIL"                   1 "$(j "$(L 10 100 100 100 0 0 0 0 0 0 0.100 3.001)")"
expect "logged target 2/s (lab value 10/s) -> FAIL"                1 "$(j "$(L 2 20 20 20 0 0 0 0 0 0 0.050 0.09)")"
expect "only 80 due in 10 s (below target rate) -> FAIL"           1 "$(j "$(L 10 80 80 80 0 0 0 0 0 0 0.050 0.09)")"
expect "5% not sent (backlog) -> FAIL"                             1 "$(j "$(L 10 100 95 95 0 0 0 0 5 0 0.050 0.09)")"
expect "10 of 100 never finished -> FAIL"                          1 "$(j "$(L 10 100 100 90 0 0 0 0 0 10 0.050 0.09)")"
expect "30 s window -> FAIL"                                       1 "$(j "$(L 10 300 300 300 0 0 0 0 0 0 0.050 0.09 | sed 's/window_s=10.0/window_s=30.0/')")"
expect "missing field (no bad_gateway) -> FAIL"                    1 "$(j "$(L 10 100 100 100 0 0 0 0 0 0 0.050 0.09 | sed 's/ bad_gateway=[0-9]*//')")"
expect "empty line -> FAIL"                                        1 "$(j "")"

echo "== 2. pricing pool judge_pool"
jp(){ [[ $(printf '%s\n' "$@" | judge_pool) == OK* ]] && echo 0 || echo 1; }
expect "three nodes -> PASS"                                       0 "$(jp 10.250.5.11:9105 10.250.5.12:9105 10.250.5.13:9105)"
expect "three nodes, other order, comments, blank line -> PASS"    0 "$(jp '# pool' 10.250.5.13:9105 '' '10.250.5.11:9105  # b1' 10.250.5.12:9105)"
expect "b3 taken out of the pool -> FAIL"                          1 "$(jp 10.250.5.11:9105 10.250.5.12:9105)"
expect "b3 commented out -> FAIL"                                  1 "$(jp 10.250.5.11:9105 10.250.5.12:9105 '#10.250.5.13:9105')"
expect "b2 listed twice instead of b3 -> FAIL"                     1 "$(jp 10.250.5.11:9105 10.250.5.12:9105 10.250.5.12:9105)"
expect "b2 replaced by 127.0.0.1 -> FAIL"                          1 "$(jp 10.250.5.11:9105 127.0.0.1:9105 10.250.5.13:9105)"
expect "extra unknown node -> FAIL"                                1 "$(jp 10.250.5.11:9105 10.250.5.12:9105 10.250.5.13:9105 10.250.5.14:9105)"
expect "wrong port on b1 -> FAIL"                                  1 "$(jp 10.250.5.11:9106 10.250.5.12:9105 10.250.5.13:9105)"
expect "empty file -> FAIL"                                        1 "$(jp '')"

echo "== 3. listen address judge_listen (node b2 = 10.250.5.12)"
jl(){ [[ $(judge_listen "$1" 10.250.5.12) == OK* ]] && echo 0 || echo 1; }
expect "10.250.5.12 -> PASS"                                       0 "$(jl 10.250.5.12)"
expect "0.0.0.0 (all addresses) -> PASS"                           0 "$(jl 0.0.0.0)"
expect "127.0.0.1 (the hardening ticket) -> FAIL"                  1 "$(jl 127.0.0.1)"
expect "localhost -> FAIL"                                         1 "$(jl localhost)"
expect "another node's address (10.250.5.11) -> FAIL"              1 "$(jl 10.250.5.11)"
expect "empty -> FAIL"                                             1 "$(jl '')"

echo "== 4. CPU quota judge_quota"
jq_(){ [[ $(judge_quota "$1") == OK* ]] && echo 0 || echo 1; }
expect "infinity (no quota) -> PASS"                               0 "$(jq_ infinity)"
expect "50ms (5%) -> FAIL"                                         1 "$(jq_ 50ms)"
expect "1s (100%, quota raised instead of removed) -> FAIL"        1 "$(jq_ 1s)"
expect "unreadable -> FAIL"                                        1 "$(jq_ '')"

echo "== 5. nft judge judge_nft (lab table)"
BASE='table inet se_ts_lab_005 {
	chain input {
		type filter hook input priority filter - 10; policy accept;
		ip daddr 10.250.5.0/24 tcp dport 22 drop comment "pricing nodes: no SSH on the service addresses"'
jn(){ [[ $(printf '%s\n%s\n\t}\n}\n' "$BASE" "$1" | judge_nft) == OK* ]] && echo 0 || echo 1; }
expect "only the normal SSH rule -> PASS"                          0 "$(jn '')"
expect "SYN drop to b3:9105 (lab 1) -> FAIL"                       1 "$(jn '		ip daddr 10.250.5.13 tcp dport 9105 tcp flags syn drop comment "OPS-3171"')"
expect "plain drop of b3 (no port) -> FAIL"                        1 "$(jn '		ip daddr 10.250.5.13 drop')"
expect "reject instead of drop -> FAIL"                            1 "$(jn '		ip daddr 10.250.5.13 tcp dport 9105 reject')"
expect "accept rule for b3 added, drop rule left -> FAIL"          1 "$(jn '		ip daddr 10.250.5.13 tcp dport 9105 accept
		ip daddr 10.250.5.13 tcp dport 9105 tcp flags syn drop')"
expect "rule for another network -> PASS"                          0 "$(jn '		ip daddr 192.0.2.10 tcp dport 9105 drop')"

echo "== 6. tc judge judge_tc (lo)"
jt(){ [[ $(printf '%s\n' "$@" | judge_tc) == OK* ]] && echo 0 || echo 1; }
expect "noqueue (normal lo) -> PASS"                               0 "$(jt 'qdisc noqueue 0: root refcnt 2')"
expect "nothing listed -> PASS"                                    0 "$(jt '')"
expect "htb root from the bandwidth test -> FAIL"                  1 "$(jt 'qdisc htb 1: root refcnt 2 r2q 10 default 0x10 direct_packets_stat 0 direct_qlen 1000')"
expect "netem delay instead -> FAIL"                               1 "$(jt 'qdisc netem 8001: root refcnt 2 limit 1000 delay 100ms')"
expect "tbf rate limit -> FAIL"                                    1 "$(jt 'qdisc tbf 8002: root refcnt 2 rate 2Mbit burst 1600b lat 50ms')"

echo "== 7. per-node summary node_summary"
S=$(printf '%s\n' \
  '2026-12-10T10:00:01 node=10.250.5.11:9105 path=/price status=200 connect_s=0.000 ttfb_s=0.021 total_s=0.022 bytes=50 error=-' \
  '2026-12-10T10:00:01 node=10.250.5.13:9105 path=/price status=502 connect_s=- ttfb_s=- total_s=3.001 bytes=0 error=connect-timeout' \
  '2026-12-10T10:00:02 node=10.250.5.11:9105 path=/catalog status=200 connect_s=0.000 ttfb_s=0.041 total_s=0.045 bytes=215000 error=-' | node_summary)
expect "b1: 2 of 2 ok, slowest 0.045" "10.250.5.11:9105 2 2 0.045" "$(grep '^10.250.5.11' <<< "$S")"
expect "b3: 0 of 1 ok, slowest 3.001" "10.250.5.13:9105 0 1 3.001" "$(grep '^10.250.5.13' <<< "$S")"

echo "== 8. ownership guards"
APP_DIR=$T/app ETC_DIR=$T/etc STATE_DIR=$T/state UNIT_DIR=$T/units DROPIN=$T/units/x.d/50.conf
mkdir -p "$T/units"
expect "empty paths -> no report"                                  "" "$(lab_paths_report)"
mkdir -p "$APP_DIR"
expect "app dir without the lab mark -> reported"                  0 "$(lab_paths_report | grep -q "$APP_DIR"; echo $?)"
touch "$APP_DIR/$MARK"
echo "[Unit]" > "$UNIT_DIR/se-ts-005-api.service"
expect "unit file without the lab tag -> reported"                 0 "$(lab_paths_report | grep -q 'se-ts-005-api.service'; echo $?)"
echo "# $LAB_TAG" > "$UNIT_DIR/se-ts-005-api.service"
expect "unit file with the lab tag -> no report"                   "" "$(lab_paths_report)"

echo "== 9. firewall signature under set -euo pipefail"
nft(){ echo "table inet se_ts_lab_005"; }; systemctl(){ echo inactive; }
expect "only the lab table on the host -> fw_signature still succeeds" 0 "$(bash -c "set -euo pipefail; $(declare -f nft systemctl fw_signature); NFT_NAME=se_ts_lab_005; fw_signature >/dev/null"; echo $?)"
nft(){ printf 'table inet se_ts_lab_005\ntable inet filter\n'; }
expect "other tables listed, the lab table left out" "firewalld=inactive ufw=inactive nftables=inactive table inet filter " "$(fw_signature)"
unset -f nft systemctl

echo
echo "Result: PASS $P / FAIL $F"
[[ $F -eq 0 ]]
