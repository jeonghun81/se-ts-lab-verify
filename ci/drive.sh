#!/bin/bash
# runs inside VM as root, cwd ~lab/raw
L=/home/lab/lab.sh; E=/etc/se-ts-lab
ck(){ echo "### $1"; bash $L check $2 > ck.tmp 2>&1; rc=$?; cat ck.tmp; echo "rc=$rc"; }
ev(){ { echo "## $(date -Is) $1"; echo '$ vmstat 1 5'; vmstat 1 5; echo '$ mpstat -P ALL 1 3'; mpstat -P ALL 1 3 | grep Average; echo '$ pidstat -u 1 3'; pidstat -u 1 3 | grep -E "Average.*(python3|dd)"; } > $1.txt 2>&1; }
api(){ systemctl show se-ts-order-api -p MainPID --value; }
for n in 1 2 3 4; do
  echo "===== lab $n" ; bash $L start $n; sleep 40
  ev lab${n}_broken
  ck "lab$n broken" $n
  case $n in
   1) W=$(pgrep -P $(api) | head -1)
      perf record -F 99 -g -p $W -o /tmp/p.data -- sleep 10 >/dev/null 2>&1; perf report -i /tmp/p.data --stdio --no-children --sort dso,sym -g none 2>/dev/null | grep -E "^ +[0-9]" | head -25 > lab1_perf_flat.txt; perf report -i /tmp/p.data --stdio --children --sort sym -g none 2>/dev/null | grep -E "^ +[0-9]" | head -30 > lab1_perf_children.txt
      awk '{n[$3" "$4]++; s[$3" "$4]+=$6; if($6>m[$3" "$4])m[$3" "$4]=$6} END{for(k in n) printf "%-30s %5d %8.4f %8.4f\n", k, n[k], s[k]/n[k], m[k]}' /var/log/se-ts-lab-api/access.log > lab1_access_agg.txt
      tail -3 /var/log/se-ts-lab-load/load.log > lab1_load.txt
      sed -i 's/^PATTERN=.*/PATTERN=none/' $E/order-api.env; systemctl restart se-ts-order-api; sleep 15; ck "lab1 wrong(none)" 1
      sed -i 's/^PATTERN=.*/PATTERN=fixed/' $E/order-api.env; ck "lab1 config-only" 1
      systemctl restart se-ts-order-api; sleep 20; ck "lab1 fixed" 1 ;;
   2) curl -s -o /dev/null -w '%{http_code} %{time_total}\n' --max-time 60 http://127.0.0.1:8080/api/v1/report > lab2_curl_broken.txt
      sed -i 's/^WORKERS=.*/WORKERS=4/' $E/order-api.env; ck "lab2 config-only" 2
      systemctl restart se-ts-order-api; sleep 20; ck "lab2 fixed" 2
      curl -s -o /dev/null -w '%{http_code} %{time_total}\n' http://127.0.0.1:8080/api/v1/report > lab2_curl_fixed.txt ;;
   3) D=$(pgrep -x dd | head -1); ps -o args -p $D > lab3_ps.txt
      timeout 5 strace -c -f -p $D > lab3_strace.txt 2>&1 || true
      tail -3 /var/log/se-ts-lab-batch/batch.log > lab3_batchlog_broken.txt
      systemctl stop se-ts-batch; ck "lab3 wrong(stop batch)" 3; systemctl start se-ts-batch
      sed -i 's/^BLOCK_SIZE=.*/BLOCK_SIZE=1048576/' $E/batch.env; systemctl restart se-ts-batch; sleep 10; ck "lab3 fixed" 3
      tail -3 /var/log/se-ts-lab-batch/batch.log > lab3_batchlog_fixed.txt ;;
   4) { systemctl show se-ts-order-api -p ControlGroup -p CPUQuotaPerSecUSec; systemctl cat se-ts-order-api; CG=/sys/fs/cgroup$(systemctl show se-ts-order-api -p ControlGroup --value); cat $CG/cpu.max; cat $CG/cpu.stat; sleep 5; cat $CG/cpu.stat; } > lab4_cgroup_broken.txt 2>&1
      systemctl restart se-ts-order-api; sleep 15; ck "lab4 wrong(restart only)" 4
      systemctl set-property --runtime se-ts-order-api.service CPUQuota=400%; sleep 15; ck "lab4 fixed(set-property runtime)" 4
      { ls -l /run/systemd/system.control/se-ts-order-api.service.d/ /etc/systemd/system/se-ts-order-api.service.d/; systemctl show se-ts-order-api -p CPUQuotaPerSecUSec; } > lab4_dropins.txt 2>&1
      systemctl daemon-reload; sleep 3; systemctl show se-ts-order-api -p CPUQuotaPerSecUSec >> lab4_dropins.txt; ck "lab4 after daemon-reload" 4
      { CG=/sys/fs/cgroup$(systemctl show se-ts-order-api -p ControlGroup --value); cat $CG/cpu.max; cat $CG/cpu.stat; sleep 5; cat $CG/cpu.stat; } > lab4_cgroup_fixed.txt 2>&1 ;;
  esac
  ev lab${n}_fixed
  bash $L reset
done
echo "===== lab 4 permanent fix (drop-in edit)"; bash $L start 4; sleep 40
sed -i 's/^CPUQuota=.*/CPUQuota=400%/' /etc/systemd/system/se-ts-order-api.service.d/40-limits.conf; systemctl daemon-reload; systemctl restart se-ts-order-api; sleep 20; ck "lab4 fixed(drop-in)" 4; bash $L reset
echo ===== wrong-number test; bash $L start 1; sleep 5; bash $L check 2; echo "rc=$?"; bash $L reset
echo "===== diag"
bash $L start 2 >/dev/null; systemctl stop se-ts-load; sed -i 's/^WORKERS=.*/WORKERS=4/' $E/order-api.env; systemctl restart se-ts-order-api; sleep 8
for i in 1 2 3 4 5; do curl -s -o /dev/null -w 'report(-X perf) %{time_total}\n' http://127.0.0.1:8080/api/v1/report; done
sed -i 's/^PYTHON_OPTS=.*/PYTHON_OPTS=/' $E/order-api.env; systemctl restart se-ts-order-api; sleep 8
for i in 1 2 3 4 5; do curl -s -o /dev/null -w 'report(no perf) %{time_total}\n' http://127.0.0.1:8080/api/v1/report; done
bash $L reset >/dev/null
TIMEFORMAT="dd bs=1M real %R user %U sys %S"; for i in 1 2 3; do time dd if=/dev/zero of=/tmp/dd.out bs=1048576 count=20 status=none; done 2>&1
readlink -f $(command -v dd); dd --version 2>&1 | head -1
TIMEFORMAT="gnudd bs=1M real %R"; command -v gnudd && for i in 1 2; do time gnudd if=/dev/zero of=/tmp/dd.out bs=1048576 count=20 status=none; done 2>&1
grep -E "run_seconds" /var/log/se-ts-lab-batch/batch.log 2>/dev/null | tail -3; sed -n '1,80p' /opt/se-ts-lab/*batch* 2>/dev/null | grep -n "dd\|time" | head
python3 -c "import sys,sysconfig;print(sys.version);print(sysconfig.get_config_var('CFLAGS'))"
echo DRIVE-DONE
