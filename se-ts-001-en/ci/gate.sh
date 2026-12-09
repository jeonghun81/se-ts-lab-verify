#!/bin/bash
# Gate: every RESULT line must be OK, the count must match, and the Success!! banner must appear.
D=${1:-out/raw}; EXPECT=${EXPECT:-35}
# results.txt repeats the drive.log RESULT lines, so read drive.log, the b01 files and restore_test.txt only
# 31 = drive + b01, 4 = restore_test (EN-M05)
r=$(grep -hE "^RESULT" "$D"/drive.log "$D"/b01_*.txt "$D"/restore_test.txt 2>/dev/null)
n=$(grep -c . <<<"$r"); ng=$(grep -c " NG" <<<"$r")
echo "RESULT lines: $n (expect $EXPECT), NG: $ng"
grep " NG" <<<"$r"
grep -q "All 4 labs solved" "$D"/drive.log && banner=1 || banner=0
echo "all-done banner seen: $banner"
[[ $n -eq $EXPECT && $ng -eq 0 && $banner -eq 1 ]] && { echo "GATE OK"; exit 0; }
echo "GATE NG"; exit 1
