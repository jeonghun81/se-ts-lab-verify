#!/bin/bash
# gate.sh self-test: good raw must pass; NG, missing, duplicate, extra and rc failures must all fail
# Usage: bash test_gate.sh <good raw directory>
G=$(dirname "$0")/gate.sh; SRC=${1:?usage: test_gate.sh <good raw directory>}; [[ -f $SRC/results.txt ]] || { echo "no results.txt in $SRC"; exit 2; }; pass=0; fail=0
t() { local name=$1 want=$2 d; d=$(mktemp -d); cp -r "$SRC"/. "$d"; eval "$3"; bash "$G" "$d" >/dev/null; local rc=$?
  if [[ $rc -eq $want ]]; then pass=$((pass+1)); echo "PASS $name"; else fail=$((fail+1)); echo "FAIL $name (rc=$rc)"; fi; rm -rf "$d"; }
t ok 0 ':'
t one-ng 1 'sed -i "s/^RESULT lab2-fixed expect=0 rc=0 OK/RESULT lab2-fixed expect=0 rc=1 NG/" $d/results.txt'
t safety-ng 1 'sed -i "s/^RESULT safety-residue OK/RESULT safety-residue NG/" $d/safety_cleanup.txt'
t missing 1 'sed -i "/^RESULT lab3-fixed /d" $d/results.txt'
t duplicate 1 'l=$(grep "^RESULT lab1-broken " $d/results.txt); echo "$l" >> $d/results.txt'
t extra 1 'echo "RESULT lab9-extra OK" >> $d/results.txt'
t okish-suffix 1 'sed -i "s/^RESULT lab4-broken .*/RESULT lab4-broken expect=1 rc=0 NOT-OK/" $d/results.txt'
t setup-rc 1 'sed -i "s/^setup rc=0$/setup rc=1/" $d/setup.txt'
t drive-undone 1 'sed -i "/^DRIVE-DONE$/d" $d/drive.log'
t drive-rc 1 'sed -i "s/^drive rc=0$/drive rc=1/" $d/drive.log'
t no-version 1 'sed -i "s/lab=SE-TS-005 version=/lab=X/" $d/setup_installed.txt'
t no-banner 1 'sed -i "s/Success!!//" $d/ck_lab4-fixed.txt'
echo "gate test: PASS $pass / FAIL $fail"; [[ $fail -eq 0 ]]
