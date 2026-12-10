#!/bin/bash
# SE-TS-004 en-0.1 acceptance driver (runs as root in the VM, cwd = ~lab/raw)
# writes each check result to results.txt as one line: "RESULT <label> expect=<0|1|2> rc=<code> <OK|NG>".
# gate.sh does the tally (item count, duplicates, expected codes).
L=/home/lab/lab.sh; E=/etc/se-ts-lab-004; S=/var/lib/se-ts-lab-004
API=se-ts-004-api; V=/srv/se-ts-lab-004; LR=/etc/logrotate.d/se-ts-004-api; LU=se-ts-lab-004
ck(){ # ck LABEL LAB_NUMBER EXPECTED (0=Success, 1=FAIL)
  echo "### $(date -Is) $1"; bash $L check "$2" > ck.tmp 2>&1; local rc=$?; cat ck.tmp; cp ck.tmp "ck_$1.txt"
  local v=NG; [[ $rc == "$3" ]] && v=OK; echo "RESULT $1 expect=$3 rc=$rc $v" | tee -a results.txt; }
pid(){ systemctl show -p MainPID --value $API; }
ev(){ # one bundle of disk evidence, as a student would collect it
  echo "## $(date -Is) $1"
  echo "\$ df -h $V"; df -h $V
  echo "\$ df -i $V"; df -i $V
  echo "\$ df -hT /"; df -hT /
  echo "\$ du -xh --max-depth=1 $V | sort -h"; du -xh --max-depth=1 $V | sort -h
  echo "\$ du -sh $V"; du -sh $V
  echo '$ lsof +L1'; lsof -nP +L1 2>/dev/null | awk -v v="$V" 'NR==1 || index($0, v)'
  echo "\$ ls -la $V/logs"; ls -la $V/logs
  echo "\$ ls -l /proc/$(pid)/fd"; ls -l "/proc/$(pid)/fd" 2>&1
  echo "\$ tail -3 $V/logs/api.log"; tail -3 $V/logs/api.log 2>&1
  echo '$ tail -4 load.log'; tail -4 /var/log/se-ts-004-load/load.log
  echo "\$ curl -s -X POST --data-binary @/etc/os-release http://127.0.0.1:8084/api/v1/upload"; curl -s -X POST --data-binary @/etc/os-release http://127.0.0.1:8084/api/v1/upload; echo
  echo "\$ sudo -u $LU dd if=/dev/zero of=$V/uploads/inbox/test.bin bs=64k count=1"; runuser -u $LU -- dd if=/dev/zero of=$V/uploads/inbox/test.bin bs=64k count=1 2>&1; rm -f $V/uploads/inbox/test.bin
  echo "\$ sudo dd if=/dev/zero of=$V/root-test.bin bs=64k count=1"; dd if=/dev/zero of=$V/root-test.bin bs=64k count=1 2>&1; rm -f $V/root-test.bin
  echo "\$ tune2fs -l $(findmnt -rno SOURCE $V) | grep -E 'Block count|Reserved block count|Free blocks|Block size|Inode count|Free inodes'"
  tune2fs -l "$(findmnt -rno SOURCE $V)" | grep -E '^(Block count|Reserved block count|Free blocks|Block size|Inode count|Free inodes):'
  echo "\$ findmnt -T $V"; findmnt -T $V
  echo '$ losetup -l'; losetup -l | awk 'NR==1 || /se-ts-lab-004/'
}
: > results.txt

for n in 1 2 3 4; do
  echo "===== lab $n"; bash $L start $n
  case $n in
   1) sleep 35; ev "lab1 broken" > lab1_broken.txt 2>&1
      grep -E '"(POST|GET)' -c $V/logs/api.log > /dev/null 2>&1
      ck "lab1-broken" 1 1
      # wrong fix 1: empty the deleted file through /proc (space comes back, but the API still logs into the deleted file)
      p=$(pid); fd=$(ls -l /proc/$p/fd | awk -v v="$V/logs/api.log" '$0 ~ v" \\(deleted\\)" {print $9}' | head -1)
      echo "truncating /proc/$p/fd/$fd" ; : > "/proc/$p/fd/$fd"; sleep 3
      { echo '$ lsof +L1'; lsof -nP +L1 2>/dev/null | awk -v v="$V" 'NR==1 || index($0, v)'; echo "\$ df -h $V"; df -h $V; } > lab1_truncated.txt 2>&1
      ck "lab1-wrong-truncate" 1 1
      # right fix: make the API reopen its log file
      systemctl reload $API; sleep 3; ck "lab1-fixed" 1 0
      ev "lab1 fixed" > lab1_fixed.txt 2>&1 ;;
   2) sleep 75; ev "lab2 broken" > lab2_broken.txt 2>&1
      { echo "\$ find $V/sessions -type f | wc -l"; find $V/sessions -type f | wc -l
        echo "\$ find $V/sessions -type f -mmin +20 | wc -l"; find $V/sessions -type f -mmin +20 | wc -l
        echo "\$ ls -lt $V/sessions | tail -3"; ls -lt $V/sessions | tail -3
        echo "\$ find $V -xdev -type f | cut -d/ -f4 | sort | uniq -c | sort -n"; find $V -xdev -type f | cut -d/ -f4 | sort | uniq -c | sort -n
        echo '$ systemctl list-timers se-ts-004-sweeper.timer'; systemctl list-timers se-ts-004-sweeper.timer --no-pager
        echo '$ systemctl status se-ts-004-sweeper --no-pager'; systemctl status se-ts-004-sweeper --no-pager 2>&1 | head -12
        echo '$ journalctl -u se-ts-004-sweeper -n 6'; journalctl -u se-ts-004-sweeper -n 6 --no-pager
        echo '$ tail -2 sweeper.log'; tail -2 /var/log/se-ts-004-sweeper/sweeper.log
        echo "\$ cat $E/sweeper.env"; cat $E/sweeper.env; } > lab2_sessions_broken.txt 2>&1
      ck "lab2-broken" 2 1
      restore_active(){ while read -r i; do [[ -f $V/sessions/sess_$i ]] || runuser -u $LU -- sh -c "printf '{}' > $V/sessions/sess_$i"; done < $E/active_sessions; }
      # wrong fix 1: delete every session file (frees the inodes, but logs everyone out)
      find $V/sessions -type f -name 'sess_*' -delete; sleep 5; ck "lab2-wrong-delete-all" 2 1; restore_active
      # wrong fix 2: right directory but TTL 0 (the sweeper deletes active sessions too)
      sed -i "s|^SESSION_DIR=.*|SESSION_DIR=$V/sessions|; s|^SESSION_TTL_MIN=.*|SESSION_TTL_MIN=0|" $E/sweeper.env; systemctl start se-ts-004-sweeper.service
      ck "lab2-wrong-ttl0" 2 1; restore_active
      sed -i "s|^SESSION_DIR=.*|SESSION_DIR=$V/session|; s|^SESSION_TTL_MIN=.*|SESSION_TTL_MIN=20|" $E/sweeper.env
      runuser -u $LU -- python3 /opt/se-ts-lab-004/fill_lab.py sessions $V/sessions > /dev/null
      # wrong fix 3: clean the expired sessions by hand, sweeper still broken
      find $V/sessions -type f -name 'sess_*' -mmin +20 -delete; sleep 5; ck "lab2-wrong-manual-only" 2 1
      # right fix: point the sweeper at the right directory and run it
      sed -i "s|^SESSION_DIR=.*|SESSION_DIR=$V/sessions|" $E/sweeper.env
      runuser -u $LU -- python3 /opt/se-ts-lab-004/fill_lab.py sessions $V/sessions > /dev/null
      systemctl start se-ts-004-sweeper.service; sleep 3; ck "lab2-fixed" 2 0
      { ev "lab2 fixed"; echo '$ tail -3 sweeper.log'; tail -3 /var/log/se-ts-004-sweeper/sweeper.log; echo "\$ cat $E/sweeper.env"; cat $E/sweeper.env; } > lab2_fixed.txt 2>&1 ;;
   3) sleep 35; ev "lab3 broken" > lab3_broken.txt 2>&1
      { echo "\$ ls -la $V/exports"; ls -la $V/exports; echo "\$ ls -la $V/exports/.staging"; ls -la $V/exports/.staging
        echo "\$ cat $V/exports/export.log"; cat $V/exports/export.log
        echo "\$ du -ah $V/exports | sort -h | tail -3"; du -ah $V/exports | sort -h | tail -3
        echo "\$ find $V -xdev -type f -size +50M -exec ls -lh {} +"; find $V -xdev -type f -size +50M -exec ls -lh {} +
        echo "\$ df -B1 $V"; df -B1 $V; echo "\$ stat -f $V"; stat -f $V; } > lab3_exports_broken.txt 2>&1
      ck "lab3-broken" 3 1
      # wrong fix 1: restart the API
      systemctl restart $API; sleep 5; ck "lab3-wrong-restart" 3 1
      # wrong fix 2: give the reserved blocks away
      d=$(findmnt -rno SOURCE $V); tune2fs -m 0 "$d" > tune_m0.txt 2>&1; sleep 3; ck "lab3-wrong-reserved" 3 1
      tune2fs -m 5 "$d" >> tune_m0.txt 2>&1; tune2fs -l "$d" | grep '^Reserved block count' >> tune_m0.txt
      # wrong fix 3: delete half of the customer documents
      cp -a $V/uploads/archive /root/archive.bak; ls $V/uploads/archive | head -300 | sed "s|^|$V/uploads/archive/|" | xargs rm -f; sleep 3
      ck "lab3-wrong-archive" 3 1
      cp -a /root/archive.bak/. $V/uploads/archive/; rm -rf /root/archive.bak
      # right fix: remove the unfinished export
      rm -f $V/exports/.staging/orders-2026-12-09.csv.partial; sleep 3; ck "lab3-fixed" 3 0
      ev "lab3 fixed" > lab3_fixed.txt 2>&1 ;;
   4) sleep 35; ev "lab4 broken" > lab4_broken.txt 2>&1
      { echo "\$ cat $LR"; cat $LR; echo '$ logrotate output of the last run'; cat $S/logrotate-last-night.txt
        echo "\$ ls -la --time-style=+%H:%M:%S $V/logs"; ls -la --time-style=+%H:%M:%S $V/logs
        sleep 20; echo '$ lsof +L1   (20 s later)'; lsof -nP +L1 2>/dev/null | awk -v v="$V" 'NR==1 || index($0, v)'
        echo "\$ df -h $V; du -sh $V"; df -h $V; du -sh $V; } > lab4_rotation_broken.txt 2>&1
      ck "lab4-broken" 4 1
      # wrong fix 1: reload only (space comes back now, the next rotation breaks it again)
      systemctl reload $API; sleep 3; ck "lab4-wrong-reload-only" 4 1; systemctl reload $API; sleep 2
      # wrong fix 2: remove the rotation config
      mv $LR /root/lr.bak; ck "lab4-wrong-no-rotation" 4 1; mv /root/lr.bak $LR
      # alternative fix: copytruncate
      cp $LR /root/lr.orig; sed -i 's/^    compress$/    compress\n    copytruncate/' $LR; systemctl reload $API; sleep 3
      ck "lab4-alt-copytruncate" 4 0; cp /root/lr.orig $LR; rm -f /root/lr.orig; systemctl reload $API; sleep 2
      # right fix: reopen the log after each rotation, and free the space now
      sed -i 's/^    notifempty$/    notifempty\n    postrotate\n        systemctl reload se-ts-004-api >\/dev\/null 2>\&1 || true\n    endscript/' $LR
      systemctl reload $API; sleep 3; ck "lab4-fixed" 4 0
      { echo "\$ cat $LR"; cat $LR; echo "\$ ls -la $V/logs"; ls -la $V/logs; echo '$ lsof +L1'; lsof -nP +L1 2>/dev/null | awk -v v="$V" 'NR==1 || index($0, v)'; echo "\$ df -h $V"; df -h $V; } > lab4_fixed.txt 2>&1 ;;
  esac
  bash $L reset
done
echo "===== start 4 with an untagged logrotate file placed after setup"
printf '/srv/se-ts-lab-004/logs/api.log {\n    weekly\n}\n' > $LR; h0=$(sha256sum $LR)
bash $L start 4 > own_start.tmp 2>&1; rc=$?; cat own_start.tmp; h1=$(sha256sum $LR)
if [[ $rc -eq 2 && "$h0" == "$h1" ]]; then v=OK; else v=NG; fi; echo "RESULT own-start4-unmarked expect=2 rc=$rc $v" | tee -a results.txt
rm -f $LR
echo "===== no check when the lab number differs"
bash $L start 1 >/dev/null 2>&1; bash $L check 2 > wn.tmp 2>&1; rc=$?; cat wn.tmp
[[ $rc -eq 2 ]] && v=OK || v=NG; echo "RESULT wrong-number expect=2 rc=$rc $v" | tee -a results.txt
bash $L reset
echo "===== reset removes the lab 4 logrotate file and the lab 3 export"
bash $L start 4 >/dev/null 2>&1; bash $L reset >/dev/null 2>&1
[[ ! -e $LR ]] && v=OK || v=NG; echo "RESULT reset-removes-logrotate expect=0 rc=0 $v" | tee -a results.txt
bash $L start 3 >/dev/null 2>&1; bash $L reset >/dev/null 2>&1
{ df -h $V; find $V/exports; } > reset_volume.txt 2>&1
[[ ! -e $V/exports/.staging ]] && [[ $(df --output=pcent $V | tail -1 | tr -dc 0-9) -lt 50 ]] && v=OK || v=NG; echo "RESULT reset-clean-volume expect=0 rc=0 $v" | tee -a results.txt
echo DRIVE-DONE
