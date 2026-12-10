#!/bin/bash
# acceptance gate: exit 0 only if each expected item appears exactly once, all OK, and setup, drive and cleanup succeeded
# Usage: bash gate.sh <raw directory>
R=${1:-out/raw}; bad=0
EXPECT=(
  safety-preflight-dropin safety-preflight-dangling safety-preflight-statedir safety-preflight-unmarked40 safety-preflight-link40 safety-preflight-volmnt
  lab1-broken lab1-wrong-ionice lab1-wrong-ioweight lab1-wrong-stop-timer lab1-wrong-tier lab1-fixed
  lab2-broken lab2-wrong-restart lab2-wrong-audit-off lab2-fixed
  lab3-broken lab3-wrong-tier lab3-wrong-unlimited lab3-wrong-swapoff lab3-fixed
  lab4-broken lab4-wrong-audit-off lab4-wrong-tier lab4-config-only lab4-fixed
  own-start3-unmarked wrong-number reset-removes-setprop reset-no-swap
  safety-cleanup-rc safety-sentinel-dropin safety-sentinel-control safety-residue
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
grep -q "lab=SE-TS-003 version=" "$R/setup_installed.txt" 2>/dev/null || { echo "GATE NG no version in the install record"; bad=1; }
grep -q 'Success!!' "$R/ck_lab4-fixed.txt" 2>/dev/null || { echo "GATE NG no Success!! banner in lab4-fixed"; bad=1; }
if [[ $bad -eq 0 ]]; then echo "GATE OK ${#EXPECT[@]}/${#EXPECT[@]}"; else echo "GATE FAIL"; fi
exit $bad
