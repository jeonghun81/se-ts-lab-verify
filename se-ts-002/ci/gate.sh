#!/bin/bash
# 인수시험 판정 게이트 (V06-m02 후속): 기대 항목이 정확히 한 번씩, 모두 OK, setup·drive·cleanup 성공일 때만 0
# 사용: bash gate.sh <raw 디렉터리>
R=${1:-out/raw}; bad=0
EXPECT=(
  safety-preflight-dropin safety-preflight-dangling safety-preflight-statedir safety-preflight-unmarked40 safety-preflight-link40 safety-preflight-slice
  lab1-broken lab1-wrong-raise-limit lab1-config-only lab1-fixed-key lab1-fixed-cap-only
  lab2-broken lab2-wrong-unprotect lab2-wrong-grow-slice lab2-wrong-stop-batch lab2-fixed
  lab3-broken lab3-wrong-drop-caches lab3-wrong-limit99 lab3-wrong-stop-guard lab3-fixed
  lab4-broken lab4-wrong-rollback-v1 lab4-wrong-unlimited lab4-fixed-runtime lab4-fixed-dropin
  own-start4-unmarked wrong-number reset-removes-setprop
  safety-cleanup-rc safety-sentinel-dropin safety-sentinel-control safety-residue
)
all=$(cat "$R/safety_preflight.txt" "$R/results.txt" "$R/safety_cleanup.txt" 2>/dev/null | grep '^RESULT ')
for k in "${EXPECT[@]}"; do
  c=$(grep -c "^RESULT $k " <<< "$all")
  if [[ $c -ne 1 ]]; then echo "GATE NG $k: ${c}회 기록 (1회여야 함)"; bad=1; continue; fi
  grep -Eq "^RESULT $k( .*)? OK( |$)" <<< "$all" || { echo "GATE NG $k: $(grep "^RESULT $k " <<< "$all")"; bad=1; }
done
n=$(grep -c . <<< "$all"); [[ $n -eq ${#EXPECT[@]} ]] || { echo "GATE NG RESULT 줄 ${n}개 (기대 ${#EXPECT[@]}개)"; bad=1; }
grep -q '^setup rc=0$' "$R/setup.txt" 2>/dev/null || { echo "GATE NG setup rc"; bad=1; }
grep -q '^DRIVE-DONE$' "$R/drive.log" 2>/dev/null || { echo "GATE NG drive 미완료"; bad=1; }
grep -q '^drive rc=0$' "$R/drive.log" 2>/dev/null || { echo "GATE NG drive rc"; bad=1; }
grep -q "lab=SE-TS-002 version=" "$R/setup_installed.txt" 2>/dev/null || { echo "GATE NG 설치 기록 버전 없음"; bad=1; }
if [[ $bad -eq 0 ]]; then echo "GATE OK ${#EXPECT[@]}/${#EXPECT[@]}"; else echo "GATE FAIL"; fi
exit $bad
