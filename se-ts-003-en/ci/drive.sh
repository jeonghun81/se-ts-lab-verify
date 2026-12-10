#!/bin/bash
# SE-TS-003 en-0.1 acceptance driver (runs as root in the VM, cwd = ~lab/raw)
# writes each check result to results.txt as one line: "RESULT <label> expect=<0|1|2> rc=<code> <OK|NG>".
# gate.sh does the tally (item count, duplicates, expected codes).
L=/home/lab/lab.sh; E=/etc/se-ts-lab-003; U=/etc/systemd/system
API=se-ts-003-api; BK=se-ts-003-backup; V=/srv/se-ts-lab-003
CTRL_RUN=/run/systemd/system.control; CTRL_ETC=/etc/systemd/system.control
SWF=/srv/se-ts-lab-003/swapfile
ck(){ # ck LABEL LAB_NUMBER EXPECTED (0=Success, 1=FAIL)
  echo "### $(date -Is) $1"; bash $L check "$2" > ck.tmp 2>&1; local rc=$?; cat ck.tmp; cp ck.tmp "ck_$1.txt"
  local v=NG; [[ $rc == "$3" ]] && v=OK; echo "RESULT $1 expect=$3 rc=$rc $v" | tee -a results.txt; }
cg(){ echo "/sys/fs/cgroup$(systemctl show -p ControlGroup --value "$1")"; }
dev(){ findmnt -rno SOURCE "$V" | sed 's#/dev/##'; }
io(){ # one bundle of I/O evidence
  local d p c; d=$(dev); p=$(systemctl show -p MainPID --value $API); c=$(cg $API)
  echo "## $(date -Is) $1"
  # the samplers run at the same time so a short backup run is still in the window
  vmstat 1 5 > io_vm.tmp 2>&1 & iostat -xz 3 2 > io_ios.tmp 2>&1 & pidstat -d 5 1 > io_pd.tmp 2>&1 & pidstat -r -p "$p" 5 1 > io_pr.tmp 2>&1 &
  echo '$ uptime'; uptime
  echo "\$ ps -eLo pid,tid,stat,wchan:32,comm | awk '\$3 ~ /D/'"; for i in 1 2 3 4 5; do ps -eLo pid,tid,stat,wchan:32,comm | awk 'NR==1 || $3 ~ /D/'; sleep 1; done
  wait
  echo '$ vmstat 1 5'; cat io_vm.tmp
  echo "\$ iostat -xz 3 2"; cat io_ios.tmp
  echo '$ pidstat -d 5 1'; cat io_pd.tmp
  echo "\$ pidstat -r -p $p 5 1"; cat io_pr.tmp
  rm -f io_vm.tmp io_ios.tmp io_pd.tmp io_pr.tmp
  echo "\$ findmnt -T $V/orders"; findmnt -T $V/orders
  echo '$ lsblk -o NAME,SIZE,TYPE,MOUNTPOINTS'; lsblk -o NAME,SIZE,TYPE,MOUNTPOINTS
  echo "\$ cat /sys/block/$d/queue/scheduler"; cat "/sys/block/$d/queue/scheduler"
  echo '$ cat /proc/pressure/io'; cat /proc/pressure/io 2>&1
  echo "\$ cat $c/io.stat"; cat "$c/io.stat" 2>&1
  echo "\$ cat $(cg $BK)/io.stat"; cat "$(cg $BK)/io.stat" 2>&1
  echo '$ systemctl list-timers se-ts-003-backup.timer'; systemctl list-timers se-ts-003-backup.timer --no-pager
  echo '$ tail -4 backup.log'; tail -4 /var/log/se-ts-003-backup/backup.log
  echo '$ tail -4 load.log'; tail -4 /var/log/se-ts-003-load/load.log
  echo '$ slowest lines in access.log'; sort -k5 -n -r /var/log/se-ts-003-api/access.log | head -5
  echo '$ grep "^# start" access.log'; grep '^# start' /var/log/se-ts-003-api/access.log | tail -2
  echo "\$ journalctl -k | grep -i -E 'i/o error|timing out|abort|reset'"; journalctl -k --since "$T" --no-pager 2>&1 | grep -i -E 'i/o error|timing out|abort|reset' | tail -5; echo "(end of kernel log matches)"
  echo '$ bash lab.sh volume'; bash $L volume
  echo '$ free -m'; free -m; echo '$ swapon --show'; swapon --show
  echo "\$ cat $c/memory.max memory.high memory.current"; cat "$c/memory.max" "$c/memory.high" "$c/memory.current" 2>&1
  echo "\$ cat $c/memory.events"; cat "$c/memory.events" 2>&1
  echo "\$ cat $c/memory.swap.current"; cat "$c/memory.swap.current" 2>&1
  echo "\$ grep -E '^(Dirty|Writeback):' /proc/meminfo"; grep -E '^(Dirty|Writeback):' /proc/meminfo
}
stack(){ # kernel stack of D-state processes (root)
  for i in $(seq 20); do
    for p in $(ps -eo pid,stat --no-headers | awk '$2 ~ /D/{print $1}'); do echo "== $(date +%T) pid $p $(cat /proc/$p/comm 2>/dev/null)"; head -12 "/proc/$p/stack" 2>/dev/null; done
    sleep 0.5
  done | head -120; }
wait_backup_running(){ local i s; for i in $(seq 120); do s=$(systemctl is-active $BK.service); [[ $s == activating || $s == active ]] && return 0; sleep 1; done; return 1; }
: > results.txt
sysctl -q kernel.task_delayacct=1 2>/dev/null || true

for n in 1 2 3 4; do
  echo "===== lab $n"; T=$(date '+%Y-%m-%d %H:%M:%S'); bash $L start $n
  case $n in
   1) wait_backup_running; sleep 1; io "lab1 during a backup run" > lab1_broken.txt 2>&1; stack > lab1_stack.txt 2>&1
      while systemctl is-active -q $BK.service; do sleep 2; done; sleep 30; io "lab1 between backup runs" > lab1_between.txt 2>&1
      sleep "${SYMPTOM_WAIT:-60}"; tail -20 /var/log/se-ts-003-load/load.log > lab1_load_broken.txt; cat /var/log/se-ts-003-backup/backup.log > lab1_backuplog.txt
      ck "lab1-broken" 1 1
      D=$U/$BK.service.d; mkdir -p "$D"
      # alternative fix: idle I/O priority for the backup. Works here because the volume uses mq-deadline, which honors I/O priority
      printf '[Service]\nIOSchedulingClass=idle\n' > "$D/50-ionice.conf"; systemctl daemon-reload; ck "lab1-alt-ionice" 1 0; rm -f "${D:?}/50-ionice.conf"
      # wrong fix 2: low IOWeight for the backup
      printf '[Service]\nIOWeight=10\n' > "$D/50-ioweight.conf"; systemctl daemon-reload; ck "lab1-wrong-ioweight" 1 1; rm -f "${D:?}/50-ioweight.conf"
      systemctl daemon-reload
      # wrong fix 3: stop the backup schedule
      systemctl stop se-ts-003-backup.timer; ck "lab1-wrong-stop-timer" 1 1; systemctl start se-ts-003-backup.timer
      # wrong fix 4: faster volume tier
      bash $L volume tier premium >/dev/null; ck "lab1-wrong-tier" 1 1; bash $L volume tier standard >/dev/null
      # right fix: bandwidth limits for the backup on the data volume
      printf '[Service]\n# limit the catalog backup on the order data volume\nIOReadBandwidthMax=%s 6M\nIOWriteBandwidthMax=%s 6M\n' $V $V > "$D/50-io-limit.conf"
      systemctl daemon-reload; ck "lab1-fixed" 1 0
      { echo "\$ systemctl cat $BK"; systemctl cat $BK; echo '$ systemctl show -p IOReadBandwidthMax -p IOWriteBandwidthMax'; systemctl show $BK -p IOReadBandwidthMax -p IOWriteBandwidthMax
        tail -3 /var/log/se-ts-003-backup/backup.log; tail -12 /var/log/se-ts-003-load/load.log; } > lab1_fixed.txt 2>&1
      rm -f "${D:?}/50-io-limit.conf"; rmdir "$D"; systemctl daemon-reload ;;
   2) sleep "${SYMPTOM_WAIT:-100}"; io "lab2 broken" > lab2_broken.txt 2>&1; stack > lab2_stack.txt 2>&1
      tail -12 /var/log/se-ts-003-load/load.log > lab2_load_broken.txt
      ck "lab2-broken" 2 1
      # wrong fix 1: restart the API
      systemctl restart $API; sleep 10; ck "lab2-wrong-restart" 2 1
      # wrong fix 2: audit log off
      sed -i 's/^AUDIT_MODE=.*/AUDIT_MODE=off/' $E/api.env; systemctl restart $API; sleep 10; ck "lab2-wrong-audit-off" 2 1
      sed -i 's/^AUDIT_MODE=.*/AUDIT_MODE=batch/' $E/api.env; systemctl restart $API
      # right fix: tier back to standard
      bash $L volume tier standard; sleep 30; ck "lab2-fixed" 2 0
      io "lab2 fixed" > lab2_fixed.txt 2>&1 ;;
   3) sleep "${SYMPTOM_WAIT:-100}"; io "lab3 broken" > lab3_broken.txt 2>&1; stack > lab3_stack.txt 2>&1
      { echo "\$ systemctl cat $API"; systemctl cat $API; echo "\$ systemctl show $API -p MemoryHigh -p MemoryMax"; systemctl show $API -p MemoryHigh -p MemoryMax
        echo "\$ grep -E 'VmRSS|VmSwap' /proc/<pid>/status"; grep -E 'VmRSS|VmSwap' "/proc/$(systemctl show -p MainPID --value $API)/status"
        echo '$ vmstat 1 5'; vmstat 1 5; } > lab3_memory_broken.txt 2>&1
      tail -12 /var/log/se-ts-003-load/load.log > lab3_load_broken.txt
      ck "lab3-broken" 3 1
      # wrong fix 1: faster tier
      bash $L volume tier premium >/dev/null; ck "lab3-wrong-tier" 3 1; bash $L volume tier standard >/dev/null
      # wrong fix 2: remove every memory limit
      systemctl set-property --runtime $API MemoryHigh=infinity MemoryMax=infinity; sleep 20; ck "lab3-wrong-unlimited" 3 1
      rm -f "${CTRL_RUN:?}/se-ts-003-api.service.d/50-MemoryHigh.conf" "${CTRL_RUN:?}/se-ts-003-api.service.d/50-MemoryMax.conf"; systemctl daemon-reload
      # wrong fix 3: swap off
      swapoff $SWF; sleep 10; ck "lab3-wrong-swapoff" 3 1; swapon $SWF
      # right fix: memory.high from the measured working set
      sed -i 's/^MemoryHigh=.*/MemoryHigh=512M/' $U/$API.service.d/40-memory.conf; systemctl daemon-reload; systemctl restart $API; sleep 45
      ck "lab3-fixed" 3 0
      io "lab3 fixed" > lab3_fixed.txt 2>&1 ;;
   4) sleep "${SYMPTOM_WAIT:-100}"; io "lab4 broken" > lab4_broken.txt 2>&1; stack > lab4_stack.txt 2>&1
      { p=$(systemctl show -p MainPID --value $API); echo "\$ strace -c -f -e trace=fsync,write -p $p   (10 s)"; timeout -s INT 10 strace -c -f -e trace=fsync,write -p "$p" 2>&1 | grep -v -e " attached" -e "detached"
        echo '$ grep -n "" api.env'; grep -n '' $E/api.env; echo '$ tail -3 audit.log'; tail -3 $V/orders/audit.log; } > lab4_app_broken.txt 2>&1
      tail -12 /var/log/se-ts-003-load/load.log > lab4_load_broken.txt
      ck "lab4-broken" 4 1
      # wrong fix 1: audit log off
      sed -i 's/^AUDIT_MODE=.*/AUDIT_MODE=off/' $E/api.env; systemctl restart $API; sleep 10; ck "lab4-wrong-audit-off" 4 1
      sed -i 's/^AUDIT_MODE=.*/AUDIT_MODE=sync/' $E/api.env; systemctl restart $API
      # wrong fix 2: faster tier
      bash $L volume tier premium >/dev/null; sleep 10; ck "lab4-wrong-tier" 4 1; bash $L volume tier standard >/dev/null
      # wrong fix 3: change the setting without a restart
      sed -i 's/^AUDIT_MODE=.*/AUDIT_MODE=batch/' $E/api.env; ck "lab4-config-only" 4 1
      # right fix: batch the audit log, restart
      systemctl restart $API; sleep 30; ck "lab4-fixed" 4 0
      io "lab4 fixed" > lab4_fixed.txt 2>&1
      { p=$(systemctl show -p MainPID --value $API); echo "\$ strace -c -f -e trace=fsync,write -p $p   (10 s)"; timeout -s INT 10 strace -c -f -e trace=fsync,write -p "$p" 2>&1 | grep -v -e " attached" -e "detached"; } > lab4_app_fixed.txt 2>&1 ;;
  esac
  bash $L reset
done
echo "===== start 3 with an untagged 40-memory.conf placed after setup"
D=$U/$API.service.d; mkdir -p "$D"; printf '[Service]\nMemoryMax=9G\n' > "$D/40-memory.conf"; h0=$(sha256sum "$D/40-memory.conf")
bash $L start 3 > own_start.tmp 2>&1; rc=$?; cat own_start.tmp; h1=$(sha256sum "$D/40-memory.conf")
if [[ $rc -eq 2 && "$h0" == "$h1" ]]; then v=OK; else v=NG; fi; echo "RESULT own-start3-unmarked expect=2 rc=$rc $v" | tee -a results.txt
rm -f "${D:?}/40-memory.conf"; rmdir "$D" 2>/dev/null; systemctl daemon-reload
echo "===== no check when the lab number differs"
bash $L start 1 >/dev/null 2>&1; bash $L check 2 > wn.tmp 2>&1; rc=$?; cat wn.tmp
[[ $rc -eq 2 ]] && v=OK || v=NG; echo "RESULT wrong-number expect=2 rc=$rc $v" | tee -a results.txt
bash $L reset
echo "===== reset also removes a persistent set-property"
bash $L start 3 >/dev/null 2>&1; systemctl set-property $API MemoryHigh=512M; ls -la $CTRL_ETC/$API.service.d/ > setprop_persistent.txt 2>&1
bash $L reset >/dev/null 2>&1; ls -la $CTRL_ETC/$API.service.d/ >> setprop_persistent.txt 2>&1
[[ ! -e $CTRL_ETC/$API.service.d/50-MemoryHigh.conf ]] && v=OK || v=NG; echo "RESULT reset-removes-setprop expect=0 rc=0 $v" | tee -a results.txt
echo "===== reset leaves no lab swap"
swapon --show > swap_after_reset.txt 2>&1; grep -q se-ts-lab-003 swap_after_reset.txt && v=NG || v=OK; echo "RESULT reset-no-swap expect=0 rc=0 $v" | tee -a results.txt
echo DRIVE-DONE
