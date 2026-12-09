#!/bin/bash
# SE-TS-002 en-0.1 acceptance driver (runs as root in the VM, cwd = ~lab/raw)
# writes each check result to results.txt as one line: "RESULT <label> expect=<0|1> rc=<code> <OK|NG>".
# gate.sh does the tally (item count, duplicates, expected codes).
L=/home/lab/lab.sh; E=/etc/se-ts-lab-002; U=/etc/systemd/system
API=se-ts-002-api; SL=se_ts_002.slice
CTRL_RUN=/run/systemd/system.control; CTRL_ETC=/etc/systemd/system.control
ck(){ # ck LABEL LAB_NUMBER EXPECTED (0=Success, 1=FAIL)
  echo "### $(date -Is) $1"; bash $L check "$2" > ck.tmp 2>&1; local rc=$?; cat ck.tmp; cp ck.tmp "ck_$1.txt"
  local v=NG; [[ $rc == "$3" ]] && v=OK; echo "RESULT $1 expect=$3 rc=$rc $v" | tee -a results.txt; }
cg(){ echo "/sys/fs/cgroup$(systemctl show -p ControlGroup --value "$1")"; }
mem(){ # one bundle of memory evidence
  local c; c=$(cg $API)
  echo "## $(date -Is) $1"
  echo '$ systemctl status se-ts-002-api --no-pager -n 0'; systemctl status $API --no-pager -n 0 2>&1 | sed -n '1,12p'
  echo '$ systemctl show se-ts-002-api -p NRestarts -p MainPID -p Result -p MemoryMax -p MemoryCurrent -p MemoryPeak'
  systemctl show $API -p NRestarts -p MainPID -p Result -p MemoryMax -p MemoryCurrent -p MemoryPeak
  if [[ $c != /sys/fs/cgroup ]]; then
    echo "\$ cat $c/memory.max memory.current memory.peak"; cat "$c/memory.max" "$c/memory.current" "$c/memory.peak" 2>&1
    echo "\$ grep -E '^(anon|file) ' $c/memory.stat"; grep -E '^(anon|file) ' "$c/memory.stat" 2>&1
    echo "\$ cat $c/memory.events"; cat "$c/memory.events" 2>&1
  else echo "(no order API cgroup: restarting)"; fi
  echo "\$ cat /sys/fs/cgroup/$SL/memory.max memory.current"; cat /sys/fs/cgroup/$SL/memory.max /sys/fs/cgroup/$SL/memory.current 2>&1
  echo "\$ grep -E '^(anon|file) ' /sys/fs/cgroup/$SL/memory.stat"; grep -E '^(anon|file) ' /sys/fs/cgroup/$SL/memory.stat 2>&1
  echo "\$ cat /sys/fs/cgroup/$SL/memory.events"; cat /sys/fs/cgroup/$SL/memory.events 2>&1
  echo '$ free -m'; free -m
  echo '$ ps -eo pid,user,rss,comm,args --sort=-rss | head -6'
  ps -eo pid,user,rss,comm,args --sort=-rss | head -6 | cut -c1-200
  echo '$ for p in <top 5 PIDs>; do echo "$p $(cat /proc/$p/oom_score) $(cat /proc/$p/oom_score_adj)"; done'
  for p in $(ps -eo pid --sort=-rss --no-headers | head -5); do echo "$p oom_score=$(cat /proc/$p/oom_score 2>&1) oom_score_adj=$(cat /proc/$p/oom_score_adj 2>&1)"; done
  echo '$ vmstat 1 3'; vmstat 1 3
  echo '$ cat /proc/pressure/memory'; cat /proc/pressure/memory 2>&1
}
klog(){ journalctl -k --since "$1" --no-pager 2>&1 | grep -iE "out of memory|oom-kill|killed process|oom_reaper|invoked oom-killer" | tail -"${2:-12}"; }
ulog(){ journalctl -u "$1" --since "$2" --no-pager -o short-iso 2>&1 | grep -E "oom|OOM|Started|Main process|Failed|Scheduled restart|Stopping|Stopped|Consumed" | tail -"${3:-12}"; }
dmesg_oom(){ # one full kernel OOM report (with the task table)
  journalctl -k --since "$1" --no-pager -o short-iso 2>&1 | awk '/invoked oom-killer/{c++} c==1{print} c==1 && /Killed process/{exit}' | head -400; }
setload(){ echo "LOAD_ARGS=$1" > $E/load.env; systemctl restart se-ts-002-load; }
: > results.txt

for n in 1 2 3 4; do
  echo "===== lab $n"; T=$(date '+%Y-%m-%d %H:%M:%S'); bash $L start $n
  sleep "${SYMPTOM_WAIT:-170}"
  { mem "lab$n broken"; echo; echo "## kernel"; klog "$T"; echo; echo "## unit"; ulog $API "$T"
    echo "## access.log start records"; grep '^# start' /var/log/se-ts-002-api/access.log | tail -5
    echo "## load.log"; tail -4 /var/log/se-ts-002-load/load.log; } > "lab${n}_broken.txt" 2>&1
  dmesg_oom "$T" > "lab${n}_dmesg_oom.txt" 2>&1
  ck "lab$n-broken" $n 1
  case $n in
   1) # memory growth trend: 6 samples, 10 s apart
      { c=$(cg $API); for i in 1 2 3 4 5 6; do echo "$(date +%T) pid=$(systemctl show -p MainPID --value $API) anon=$(awk '$1=="anon"{print $2}' "$c/memory.stat") current=$(cat "$c/memory.current")"; sleep 10; c=$(cg $API); done
        echo '$ systemctl show -p NRestarts'; systemctl show $API -p NRestarts; } > lab1_growth_broken.txt 2>&1
      grep -n "" $E/api.env > lab1_config.txt
      # wrong fix 1: raise only the limit to 1GiB (the leak goes on)
      systemctl set-property --runtime $API MemoryMax=1G; ck "lab1-wrong-raise-limit" 1 1
      rm -f $CTRL_RUN/$API.service.d/50-MemoryMax.conf; systemctl daemon-reload
      # wrong fix 2: change the setting without a restart
      sed -i 's/^CACHE_KEY=.*/CACHE_KEY=product/' $E/api.env; ck "lab1-config-only" 1 1
      # right fix A: fix the cache key and restart
      systemctl restart $API; sleep 20; ck "lab1-fixed-key" 1 0
      { c=$(cg $API); for i in 1 2 3 4 5 6; do echo "$(date +%T) pid=$(systemctl show -p MainPID --value $API) anon=$(awk '$1=="anon"{print $2}' "$c/memory.stat") current=$(cat "$c/memory.current")"; sleep 10; done; } > lab1_growth_fixed.txt 2>&1
      # right fix B: keep the cache key (url), add a cap of 500 (safety net)
      sed -i 's/^CACHE_KEY=.*/CACHE_KEY=url/; s/^CACHE_MAX=.*/CACHE_MAX=500/' $E/api.env; systemctl restart $API; sleep 20
      ck "lab1-fixed-cap-only" 1 0
      mem "lab1 fixed (cap only)" > lab1_fixed.txt 2>&1 ;;
   2) { echo '$ systemctl cat se-ts-002-batch'; systemctl cat se-ts-002-batch; echo '$ batch.env'; grep -v '^#' $E/batch.env
        echo '$ tail batch.log'; tail -6 /var/log/se-ts-002-batch/batch.log
        echo '$ systemctl show se-ts-002-batch -p NRestarts -p MainPID'; systemctl show se-ts-002-batch -p NRestarts -p MainPID
        echo '$ cat /proc/<batch>/oom_score_adj'; cat /proc/"$(systemctl show -p MainPID --value se-ts-002-batch)"/oom_score_adj
        echo "\$ cat /sys/fs/cgroup/$SL/memory.max memory.peak"; cat /sys/fs/cgroup/$SL/memory.max /sys/fs/cgroup/$SL/memory.peak; } > lab2_batch_broken.txt 2>&1
      # wrong fix 1: remove only the batch protection (OOMScoreAdjust=-1000), so now the batch is killed
      sed -i 's/^OOMScoreAdjust=.*/OOMScoreAdjust=0/' $U/se-ts-002-batch.service.d/40-protect.conf; systemctl daemon-reload; systemctl restart se-ts-002-batch
      sleep 30; ck "lab2-wrong-unprotect" 2 1
      { T2=$(date -d '-4 min' '+%Y-%m-%d %H:%M:%S'); klog "$T2" 6; ulog se-ts-002-batch "$T2" 8; } > lab2_unprotect.txt 2>&1
      sed -i 's/^OOMScoreAdjust=.*/OOMScoreAdjust=-1000/' $U/se-ts-002-batch.service.d/40-protect.conf; systemctl daemon-reload; systemctl restart se-ts-002-batch
      # wrong fix 2: grow the slice ('server memory') to 2GiB
      systemctl set-property --runtime $SL MemoryMax=2G; sleep 15; ck "lab2-wrong-grow-slice" 2 1
      rm -f $CTRL_RUN/$SL.d/50-MemoryMax.conf; systemctl daemon-reload; sleep 2
      # wrong fix 3: stop the batch
      systemctl stop se-ts-002-batch; ck "lab2-wrong-stop-batch" 2 1; systemctl start se-ts-002-batch
      # right fix: process in chunks (stream)
      sed -i 's/^EXPORT_MODE=.*/EXPORT_MODE=stream/' $E/batch.env; systemctl restart se-ts-002-batch; sleep 10
      ck "lab2-fixed" 2 0
      { tail -4 /var/log/se-ts-002-batch/batch.log; echo "\$ cat /sys/fs/cgroup/$SL/memory.current"; cat /sys/fs/cgroup/$SL/memory.current; } > lab2_batch_fixed.txt 2>&1 ;;
   3) { echo '$ tail guard.log'; tail -8 /var/log/se-ts-002-guard/guard.log; echo '$ tail backup.log'; tail -3 /var/log/se-ts-002-backup/backup.log
        echo '$ grep -E "^(MemTotal|MemFree|MemAvailable|Buffers|Cached|Shmem|Active\(file\)|Inactive\(file\)):" /proc/meminfo'
        grep -E '^(MemTotal|MemFree|MemAvailable|Buffers|Cached|Shmem|Active\(file\)|Inactive\(file\)):' /proc/meminfo
        echo '$ free -m'; free -m; echo '$ guard.env'; grep -v '^#' $E/guard.env
        echo '$ journalctl -u se-ts-002-api (restart records)'; ulog $API "$T" 10
        echo '$ du -h --apparent-size / du -h archive.img'; du -h --apparent-size /var/lib/private/se-ts-002-backup/archive.img; du -h /var/lib/private/se-ts-002-backup/archive.img
        echo '$ kernel OOM'; klog "$T" 3; echo "(no lines above means no kernel OOM records)"; } > lab3_guard_broken.txt 2>&1
      # wrong fix 1: only drop the cache (the backup fills it again)
      sync; echo 3 > /proc/sys/vm/drop_caches; free -m > lab3_after_drop.txt; ck "lab3-wrong-drop-caches" 3 1
      # wrong fix 2: only raise the threshold to 99%
      sed -i 's/^GUARD_LIMIT_PCT=.*/GUARD_LIMIT_PCT=99/' $E/guard.env; systemctl restart se-ts-002-guard; ck "lab3-wrong-limit99" 3 1
      sed -i 's/^GUARD_LIMIT_PCT=.*/GUARD_LIMIT_PCT=85/' $E/guard.env
      # wrong fix 3: stop the guard
      systemctl stop se-ts-002-guard; ck "lab3-wrong-stop-guard" 3 1
      # right fix: use MemAvailable
      sed -i 's/^GUARD_METRIC=.*/GUARD_METRIC=available/' $E/guard.env; systemctl start se-ts-002-guard; ck "lab3-fixed" 3 0
      { tail -4 /var/log/se-ts-002-guard/guard.log; free -m; } > lab3_guard_fixed.txt 2>&1 ;;
   4) { echo '$ systemctl cat se-ts-002-api (drop-in)'; systemctl cat $API | sed -n '/40-memory/,$p'; echo '$ api.env'; grep -v '^#' $E/api.env
        echo '$ grep start access.log'; grep '^# start' /var/log/se-ts-002-api/access.log | tail -4
        echo '$ last request before each restart'; awk '/^# start/{print prev} {prev=$0}' /var/log/se-ts-002-api/access.log | tail -4; } > lab4_config_broken.txt 2>&1
      # wrong fix 1: roll the catalog back to v1
      sed -i 's/^CATALOG=.*/CATALOG=v1/' $E/api.env; systemctl restart $API; sleep 20; ck "lab4-wrong-rollback-v1" 4 1
      sed -i 's/^CATALOG=.*/CATALOG=v2/' $E/api.env; systemctl restart $API
      # wrong fix 2: remove the limit
      systemctl set-property --runtime $API MemoryMax=infinity; sleep 20; ck "lab4-wrong-unlimited" 4 1
      rm -f $CTRL_RUN/$API.service.d/50-MemoryMax.conf; systemctl daemon-reload
      # right fix A: raise the limit at runtime (temporary)
      systemctl set-property --runtime $API MemoryMax=384M; sleep 20; ck "lab4-fixed-runtime" 4 0
      { ls -l $CTRL_RUN/$API.service.d/; cat $CTRL_RUN/$API.service.d/50-MemoryMax.conf; } > lab4_dropins.txt 2>&1
      # right fix B: remove the runtime value, use only the persistent drop-in
      rm -f $CTRL_RUN/$API.service.d/50-MemoryMax.conf; sed -i 's/^MemoryMax=.*/MemoryMax=384M/' $U/$API.service.d/40-memory.conf
      systemctl daemon-reload; systemctl restart $API; sleep 20
      { echo "## drop-in only"; ls -la $CTRL_RUN/$API.service.d/ 2>&1; systemctl show $API -p MemoryMax; cat "$(cg $API)/memory.max"; } >> lab4_dropins.txt 2>&1
      ck "lab4-fixed-dropin" 4 0
      mem "lab4 fixed" > lab4_fixed.txt 2>&1 ;;
  esac
  bash $L reset
done
echo "===== start 4 with an untagged 40-memory.conf placed after setup"
D=$U/$API.service.d; mkdir -p $D; printf '[Service]\nMemoryMax=9G\n' > $D/40-memory.conf; h0=$(sha256sum $D/40-memory.conf)
bash $L start 4 > own_start.tmp 2>&1; rc=$?; cat own_start.tmp; h1=$(sha256sum $D/40-memory.conf)
if [[ $rc -eq 2 && "$h0" == "$h1" ]]; then v=OK; else v=NG; fi; echo "RESULT own-start4-unmarked expect=2 rc=$rc $v" | tee -a results.txt
rm -f $D/40-memory.conf; rmdir $D 2>/dev/null; systemctl daemon-reload
echo "===== no check when the lab number differs"
bash $L start 1 >/dev/null 2>&1; bash $L check 2 > wn.tmp 2>&1; rc=$?; cat wn.tmp
[[ $rc -eq 2 ]] && v=OK || v=NG; echo "RESULT wrong-number expect=2 rc=$rc $v" | tee -a results.txt
bash $L reset
echo "===== reset also removes a persistent set-property"
bash $L start 4 >/dev/null 2>&1; systemctl set-property $API MemoryMax=384M; ls -la $CTRL_ETC/$API.service.d/ > setprop_persistent.txt 2>&1
bash $L reset >/dev/null 2>&1; ls -la $CTRL_ETC/$API.service.d/ >> setprop_persistent.txt 2>&1
[[ ! -e $CTRL_ETC/$API.service.d/50-MemoryMax.conf ]] && v=OK || v=NG; echo "RESULT reset-removes-setprop expect=0 rc=0 $v" | tee -a results.txt
python3 -c "import sys;print(sys.version)"
echo DRIVE-DONE
