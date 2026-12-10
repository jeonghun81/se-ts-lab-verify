#!/bin/bash
# acceptance gate: exit 0 only if each expected item appears exactly once, all OK, and setup, drive and cleanup succeeded
# Usage: bash gate.sh <raw directory>
R=${1:-out/raw}; bad=0
EXPECT=(
  safety-preflight-dropin safety-preflight-dangling safety-preflight-statedir safety-preflight-address safety-preflight-nfttable safety-preflight-loqdisc
  lab1-broken lab1-wrong-pool lab1-wrong-timeout lab1-wrong-table lab1-fixed
  lab2-broken lab2-wrong-pool lab2-wrong-restart lab2-wrong-no-restart lab2-fixed
  lab3-broken lab3-wrong-restart-api lab3-wrong-workms lab3-wrong-pool lab3-fixed
  lab4-broken lab4-wrong-restart-b3 lab4-wrong-pool lab4-fixed
  own-start3-unmarked wrong-number reset-lab1-rule reset-lab2-listen reset-lab3-dropin reset-lab4-tc
  safety-cleanup-rc safety-sentinel-dropin safety-sentinel-net safety-residue
)
all=$(cat "$R/safety_preflight.txt" "$R/results.txt" "$R/safety_cleanup.txt" 2>/dev/null | grep '^RESULT ')
for k in "${EXPECT[@]}"; do
  c=$(grep -c "^RESULT $k " <<< "$all")
  if [[ $c -ne 1 ]]; then echo "GATE NG $k: logged ${c} times (must be 1)"; bad=1; continue; fi
  grep -Eq "^RESULT $k( .*)? OK( |$)" <<< "$all" || { echo "GATE NG $k: $(grep "^RESULT $k " <<< "$all")"; bad=1; }
done
n=$(grep -c . <<< "$all"); [[ $n -eq ${#EXPECT[@]} ]] || { echo "GATE NG ${n} RESULT lines (expected ${#EXPECT[@]})"; bad=1; }
grep -q '^setup rc=0$' "$R/setup.txt" 2>/dev/null || { echo "GATE NG setup rc"; bad=1; }
grep -q '^DRIVE-DONE$' "$R/drive.log" 2>/dev/null || { echo "GATE NG drive not finished"; bad=1; }
grep -q '^drive rc=0$' "$R/drive.log" 2>/dev/null || { echo "GATE NG drive rc"; bad=1; }
grep -q "lab=SE-TS-005 version=" "$R/setup_installed.txt" 2>/dev/null || { echo "GATE NG no version in the install record"; bad=1; }
grep -q 'Success!!' "$R/ck_lab4-fixed.txt" 2>/dev/null || { echo "GATE NG no Success!! banner in lab4-fixed"; bad=1; }
if [[ $bad -eq 0 ]]; then echo "GATE OK ${#EXPECT[@]}/${#EXPECT[@]}"; else echo "GATE FAIL"; fi
exit $bad
