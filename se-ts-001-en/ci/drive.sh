#!/bin/bash
# SE-TS-001 English edition (en-0.1) acceptance driver, based on v0.6 driver.
# 원본: SE-TS-001 v0.5 인수시험 드라이버 (VM 안에서 root로 실행, cwd = ~lab/raw)
# 각 check 결과를 "RESULT <라벨> expect=<0|1> rc=<코드> <OK|NG>" 한 줄로 남긴다.
L=/home/lab/lab.sh; E=/etc/se-ts-lab; CTRL=se-ts-order-api.service.d
ck(){ # ck 라벨 실습번호 기대(0=Success,1=FAIL)
  echo "### $1"; bash $L check "$2" > ck.tmp 2>&1; local rc=$?; cat ck.tmp
  local v=NG; [[ $rc == "$3" ]] && v=OK; echo "RESULT $1 expect=$3 rc=$rc $v" | tee -a results.txt; }
ev(){ { echo "## $(date -Is) $1"; echo '$ vmstat 1 5'; vmstat 1 5; echo '$ mpstat -P ALL 1 3'; mpstat -P ALL 1 3 | grep Average; echo '$ pidstat -u 1 3'; pidstat -u 1 3 | grep -E "Average.*(python3|dd)"; } > "$1.txt" 2>&1; }
api(){ systemctl show se-ts-order-api -p MainPID --value; }
cgpath(){ echo "/sys/fs/cgroup$(systemctl show -p ControlGroup --value se-ts-order-api)"; }
setload(){ echo "LOAD_ARGS=$1" > $E/load.env; systemctl restart se-ts-load; }
: > results.txt
for n in 1 2 3 4; do
  echo "===== lab $n"; bash $L start $n; sleep 40
  ev lab${n}_broken
  ck "lab$n-broken" $n 1
  orig=$(sed -n 's/^LOAD_ARGS=//p' $E/load.env)
  case $n in
   1) W=$(pgrep -P "$(api)" | head -1)
      perf record -F 99 -g -p "$W" -o /tmp/p.data -- sleep 10 >/dev/null 2>&1
      perf report -i /tmp/p.data --stdio --no-children --sort dso,sym -g none 2>/dev/null | grep -E "^ +[0-9]" | head -25 > lab1_perf_flat.txt
      perf report -i /tmp/p.data --stdio --children --sort sym -g none 2>/dev/null | grep -E "^ +[0-9]" | head -30 > lab1_perf_children.txt
      # English edition: the same perf commands as shown on the slide, exact output for the slide
      { echo "\$ sudo perf record -F 99 -g -p <worker PID> -- sleep 10"; echo "\$ sudo perf report --stdio --no-children --sort dso,sym"; perf report -i /tmp/p.data --stdio --no-children --sort dso,sym -g none 2>/dev/null | grep -E "^ +[0-9]" | head -6; } > lab1_perf_slide.txt
      # 수강 자료의 집계 명령 그대로 (sudo, 머리 줄 제외)
      sudo awk '$2 ~ /^(GET|POST)$/ {k=$3" "$4; n[k]++; s[k]+=$6; if($6>m[k])m[k]=$6} END{for(k in n) printf "%-30s %5d %8.3f %8.3f\n", k, n[k], s[k]/n[k], m[k]}' /var/log/se-ts-lab-api/access.log > lab1_access_agg.txt
      sudo grep -c '^#' /var/log/se-ts-lab-api/access.log > lab1_access_headerlines.txt
      sudo tail -3 /var/log/se-ts-lab-load/load.log > lab1_load.txt
      setload "--mode orders --rps 5 --bad-every 10"; sleep 25; ck "lab1-wrong-lower-rps" 1 1; setload "$orig"
      # V05-M01: 실행 중 부하만 낮추고 파일은 원래대로 되돌림 (재시작 안 함) → FAIL
      setload "--mode orders --rps 5 --bad-every 10"; echo "LOAD_ARGS=$orig" > $E/load.env; sleep 25; ck "lab1-wrong-file-restored-only" 1 1; systemctl restart se-ts-load
      systemctl stop se-ts-load; ck "lab1-wrong-stop-load" 1 1; systemctl start se-ts-load
      sed -i 's/^PATTERN=.*/PATTERN=none/' $E/order-api.env; systemctl restart se-ts-order-api; sleep 20; ck "lab1-wrong-none" 1 1
      sed -i 's/^PATTERN=.*/PATTERN=fixed/' $E/order-api.env; ck "lab1-config-only" 1 1
      systemctl restart se-ts-order-api; sleep 25; ck "lab1-fixed" 1 0
      sudo tail -3 /var/log/se-ts-lab-load/load.log > lab1_load_fixed.txt ;;
   2) curl -s -o /dev/null -w '%{http_code} %{time_total}\n' --max-time 60 http://127.0.0.1:8080/api/v1/report > lab2_curl_broken.txt
      sudo tail -3 /var/log/se-ts-lab-load/load.log > lab2_load_broken.txt
      sed -i 's/^WORKERS=.*/WORKERS=4/' $E/order-api.env; ck "lab2-config-only" 2 1
      setload "--mode report --rps 10"; systemctl restart se-ts-order-api; sleep 25; ck "lab2-wrong-lower-rps" 2 1; setload "$orig"
      sleep 25; ck "lab2-fixed" 2 0
      sudo tail -3 /var/log/se-ts-lab-load/load.log > lab2_load_fixed.txt
      curl -s -o /dev/null -w '%{http_code} %{time_total}\n' http://127.0.0.1:8080/api/v1/report > lab2_curl_fixed.txt ;;
   3) D=$(pgrep -x dd | head -1); ps -o args -p "$D" > lab3_ps.txt
      timeout 5 strace -c -f -p "$D" > lab3_strace.txt 2>&1 || true
      sudo tail -3 /var/log/se-ts-lab-batch/batch.log > lab3_batchlog_broken.txt
      systemctl stop se-ts-batch; ck "lab3-wrong-stop-batch" 3 1; systemctl start se-ts-batch
      sed -i 's/^BLOCK_SIZE=.*/BLOCK_SIZE=1048576/' $E/batch.env; systemctl restart se-ts-batch
      systemctl stop se-ts-order-api; sleep 10; ck "lab3-wrong-api-stopped" 3 1; systemctl start se-ts-order-api; sleep 10
      ck "lab3-fixed" 3 0
      sudo tail -3 /var/log/se-ts-lab-batch/batch.log > lab3_batchlog_fixed.txt ;;
   4) { systemctl show se-ts-order-api -p ControlGroup -p CPUQuotaPerSecUSec; systemctl cat se-ts-order-api; CG=$(cgpath); echo "CG=$CG"; cat "$CG/cpu.max"; cat "$CG/cpu.stat"; sleep 5; cat "$CG/cpu.stat"; } > lab4_cgroup_broken.txt 2>&1
      { echo '$ pidstat -u 1 3 (python3)'; pidstat -u 1 3 | grep -E "Average.*python3"; } > lab4_pidstat_broken.txt 2>&1
      sudo tail -3 /var/log/se-ts-lab-load/load.log > lab4_load_broken.txt
      systemctl restart se-ts-order-api; sleep 20; ck "lab4-wrong-restart-only" 4 1
      systemctl set-property --runtime se-ts-order-api.service CPUQuota=400%; sleep 20; ck "lab4-fixed-runtime" 4 0
      { ls -l /run/systemd/system.control/$CTRL/ /etc/systemd/system/$CTRL/; cat /run/systemd/system.control/$CTRL/50-CPUQuota.conf; systemctl show se-ts-order-api -p CPUQuotaPerSecUSec; } > lab4_dropins.txt 2>&1
      systemctl daemon-reload; sleep 3; systemctl show se-ts-order-api -p CPUQuotaPerSecUSec >> lab4_dropins.txt; ck "lab4-after-daemon-reload" 4 0
      { CG=$(cgpath); cat "$CG/cpu.max"; cat "$CG/cpu.stat"; sleep 5; cat "$CG/cpu.stat"; } > lab4_cgroup_fixed.txt 2>&1
      # V04-M05: 런타임 설정을 지우면 다시 FAIL 이어야 함 (런타임이 실제 해결 수단이었는지 확인)
      rm -f /run/systemd/system.control/$CTRL/50-CPUQuota.conf; systemctl daemon-reload; systemctl restart se-ts-order-api; sleep 25
      { echo "## runtime removed"; ls -la /run/systemd/system.control/$CTRL/ /etc/systemd/system.control/$CTRL/ 2>&1; systemctl show se-ts-order-api -p CPUQuotaPerSecUSec; cat "$(cgpath)/cpu.max"; } >> lab4_dropins.txt 2>&1
      ck "lab4-runtime-removed" 4 1
      # V04-M05: 영구 드롭인만으로 해결 (system.control 에 아무것도 없음을 먼저 기록)
      { echo "## drop-in only"; ls -la /run/systemd/system.control/$CTRL/ /etc/systemd/system.control/$CTRL/ 2>&1; } >> lab4_dropins.txt
      sed -i 's/^CPUQuota=.*/CPUQuota=400%/' /etc/systemd/system/$CTRL/40-limits.conf; systemctl daemon-reload; systemctl restart se-ts-order-api; sleep 25
      { systemctl cat se-ts-order-api | grep -A3 '40-limits'; systemctl show se-ts-order-api -p CPUQuotaPerSecUSec; cat "$(cgpath)/cpu.max"; } >> lab4_dropins.txt 2>&1
      ck "lab4-fixed-dropin-only" 4 0
      { echo '$ pidstat -u 1 3 (python3)'; pidstat -u 1 3 | grep -E "Average.*python3"; } > lab4_pidstat_fixed.txt 2>&1 ;;
  esac
  ev lab${n}_fixed
  bash $L reset
done
echo "===== lab 4 permanent set-property (system.control 영구 설정)"
bash $L start 4; sleep 40; systemctl set-property se-ts-order-api.service CPUQuota=400%; sleep 20; ck "lab4-fixed-setproperty-persistent" 4 0
ls -la /etc/systemd/system.control/$CTRL/ > lab4_persistent.txt 2>&1; bash $L reset
ls -la /etc/systemd/system.control/$CTRL/ >> lab4_persistent.txt 2>&1; echo "after reset rc=$?" >> lab4_persistent.txt
echo "===== V05-B01: 설치 뒤 표시 없는 40-limits.conf 를 둔 채 start 4"
mkdir -p /etc/systemd/system/$CTRL; printf '[Service]\nCPUQuota=123%%\n' > /etc/systemd/system/$CTRL/40-limits.conf; h0=$(sha256sum /etc/systemd/system/$CTRL/40-limits.conf)
bash $L start 4 > b01_start.tmp 2>&1; rc=$?; cat b01_start.tmp; h1=$(sha256sum /etc/systemd/system/$CTRL/40-limits.conf)
if [[ $rc -ne 0 && "$h0" == "$h1" ]]; then v=OK; else v=NG; fi; echo "RESULT b01-start4-unmarked expect=2 rc=$rc $v" | tee -a results.txt
rm -f /etc/systemd/system/$CTRL/40-limits.conf; rmdir /etc/systemd/system/$CTRL; systemctl daemon-reload
echo "===== wrong-number test"; bash $L start 1; sleep 5; bash $L check 2; echo "rc=$?"; bash $L reset
echo "===== timing"
TIMEFORMAT="dd bs=1M real %R user %U sys %S"; for i in 1 2 3; do time dd if=/dev/zero of=/tmp/dd.out bs=1048576 count=20 status=none; done 2>&1
python3 -c "import sys,sysconfig;print(sys.version);print(sysconfig.get_config_var('CFLAGS'))"
echo "===== regex timing (idle VM, after cleanup of load)"; python3 /home/lab/rx_vm.py | tee lab1_regex_timing.txt
echo DRIVE-DONE
