#!/bin/bash
# EN-M05: prove restore.sh on an installed VM (run as root, cwd = ~lab/raw).
# Fresh setup -> start lab 1 (services running) -> user sentinels -> sudo bash restore.sh -y
# Expect: rc=0, lab services and files gone, port 8080 closed, user files kept. A second run says
# "Nothing to remove" (rc=2).
L=/home/lab/lab.sh; RS=/home/lab/restore.sh
D=/etc/systemd/system/se-ts-order-api.service.d; C=/etc/systemd/system.control/se-ts-order-api.service.d
snap(){ ls -d /opt/se-ts* /etc/se-ts* /var/lib/se-ts* /var/lib/private/se-ts* /var/log/se-ts* /var/log/private/se-ts* /etc/systemd/system/se-ts* /run/systemd/system.control/se-ts* /etc/systemd/system.control/se-ts* 2>/dev/null; }
r(){ echo "RESULT restore-$1 $2" ; }
echo "## setup + start 1"
bash $L setup > rs_setup.tmp 2>&1; echo "setup rc=$?"; tail -3 rs_setup.tmp
bash $L start 1; sleep 30
echo "## before restore"; systemctl list-units 'se-ts-*' --all --no-legend; ss -ltn | grep ':8080 ' || echo "8080 not listening"
mkdir -p $D $C; printf '[Service]\n# student sentinel\n' > $D/90-student.conf; printf '[Service]\n# other sentinel\n' > $C/60-other.conf
echo "my notes" > /root/student-notes.txt
h0=$(sha256sum $D/90-student.conf $C/60-other.conf /root/student-notes.txt)
echo "## sudo bash restore.sh -y"
bash $RS -y; rc=$?; echo "restore rc=$rc"
[[ $rc -eq 0 ]] && r rc0 "OK (rc=0)" || r rc0 "NG (rc=$rc)"
h1=$(sha256sum $D/90-student.conf $C/60-other.conf /root/student-notes.txt 2>&1)
[[ "$h0" == "$h1" ]] && r user-files-kept "OK" || { r user-files-kept "NG"; echo "$h1"; }
ls -l /root/se-ts-lab-pkgs.changed.*.txt 2>&1
echo "## residue (lab assets, units, port; user sentinels removed first)"
rm -rf $D $C; rmdir /etc/systemd/system.control 2>/dev/null; rm -f /root/student-notes.txt; systemctl daemon-reload
res=$(snap; systemctl list-units 'se-ts-*' --all --no-legend; ss -ltn | grep ':8080 ')
echo "${res:-none}"; [[ -z $res ]] && r residue "OK (none)" || r residue "NG"
pgrep -af "se-ts|order_api|loadgen" || echo "no lab processes"
echo "## second run"
bash $RS -y; rc2=$?; echo "second restore rc=$rc2"
[[ $rc2 -eq 2 ]] && r second-run "OK (rc=2, nothing to remove)" || r second-run "NG (rc=$rc2)"
