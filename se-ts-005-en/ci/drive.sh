#!/bin/bash
# SE-TS-005 en-0.1 acceptance driver (runs as root in the VM, cwd = ~lab/raw)
# writes each check result to results.txt as one line: "RESULT <label> expect=<0|1|2> rc=<code> <OK|NG>".
# gate.sh does the tally (item count, duplicates, expected codes).
L=/home/lab/lab.sh; E=/etc/se-ts-lab-005
UL=/var/log/se-ts-005-api/upstream.log; LL=/var/log/se-ts-005-load/load.log
T="inet se_ts_lab_005"; DI=/etc/systemd/system/se-ts-005-pricing@b1.service.d/50-cpu-limit.conf
W='dns=%{time_namelookup} connect=%{time_connect} ttfb=%{time_starttransfer} total=%{time_total} code=%{http_code} size=%{size_download}\n'
ck(){ # ck LABEL LAB_NUMBER EXPECTED (0=Success, 1=FAIL)
  echo "### $(date -Is) $1"; bash $L check "$2" > ck.tmp 2>&1; local rc=$?; cat ck.tmp; cp ck.tmp "ck_$1.txt"
  local v=NG; [[ $rc == "$3" ]] && v=OK; echo "RESULT $1 expect=$3 rc=$rc $v" | tee -a results.txt; }
summ(){ # per node over the last N seconds of upstream.log: calls, ok, errors, p50/p99/max total_s
  awk -v t="$(date -d "-${1:-30} sec" +%Y-%m-%dT%H:%M:%S)" '$1>=t { for(i=2;i<=NF;i++){split($i,kv,"="); v[kv[1]]=kv[2]}
    n=v["node"]; c[n]++; if(v["status"]=="200") ok[n]++; else er[n" "v["error"]]++; tt[n]=tt[n] " " v["total_s"]; cn[n]=cn[n] " " v["connect_s"]; fb[n]=fb[n] " " v["ttfb_s"]
    if(v["ttfb_s"]!="-"){ ft[n]+=v["ttfb_s"]; fn[n]++; if(v["ttfb_s"]+0>fm[n]+0) fm[n]=v["ttfb_s"] } if(v["total_s"]+0>tm[n]+0) tm[n]=v["total_s"] }
    END { for(n in c){ printf "%s calls=%d ok=%d avg_ttfb_s=%.3f max_ttfb_s=%.3f max_total_s=%.3f\n", n, c[n], ok[n], (fn[n]?ft[n]/fn[n]:0), fm[n], tm[n] } for(k in er) printf "  errors %s x%d\n", k, er[k] }' "$UL" | sort; }
summ2(){ # per node and path over the last N seconds: calls, avg and max total_s
  awk -v t="$(date -d "-${1:-30} sec" +%Y-%m-%dT%H:%M:%S)" '$1>=t { for(i=2;i<=NF;i++){split($i,kv,"="); v[kv[1]]=kv[2]}
    k=v["node"] " " v["path"]; c[k]++; s[k]+=v["total_s"]; if(v["total_s"]+0>m[k]+0) m[k]=v["total_s"] }
    END { for(k in c) printf "%s calls=%d avg_total_s=%.3f max_total_s=%.3f\n", k, c[k], s[k]/c[k], m[k] }' "$UL" | sort; }
ev(){ # one bundle of evidence, as a student would collect it (ev LABEL NODE_IP)
  local ip=${2:-10.250.5.13}; echo "## $(date -Is) $1"
  echo '$ tail -3 load.log'; tail -3 $LL
  echo "\$ for i in 1 2 3 4 5 6; do curl -s -o /dev/null -w '...' http://127.0.0.1:8085/api/v1/quote; done"
  for i in 1 2 3 4 5 6; do curl -s -o /dev/null -m 10 -w "$W" http://127.0.0.1:8085/api/v1/quote; done
  echo '$ tail -6 upstream.log'; tail -6 $UL
  echo '$ per node, last 30 s of upstream.log'; summ 30
  echo '$ per node and path, last 30 s'; summ2 30
  for n in 11 12 13; do
    for p in health price catalog; do echo -n "\$ curl -w ... http://10.250.5.$n:9105/$p  ->  "; curl -s -o /dev/null --connect-timeout 3 -m 10 -w "$W" "http://10.250.5.$n:9105/$p"; echo " rc=$?"; done
  done
  for n in 11 12 13; do for i in 1 2 3; do echo -n "\$ catalog x3 10.250.5.$n -> "; curl -s -o /dev/null -m 10 -w "$W" "http://10.250.5.$n:9105/catalog"; done; done
  echo '$ ss -tan state syn-sent'; ss -tan state syn-sent
  echo '$ ss -ltn sport = :9105'; ss -ltn 'sport = :9105'
  echo '$ ss -tn dst 10.250.5.0/24 | head'; ss -tn dst 10.250.5.0/24 | head -8
  echo "\$ nft -a list table $T"; nft -a list table $T
  echo '$ tc -s qdisc show dev lo'; tc -s qdisc show dev lo; echo '$ tc class show dev lo'; tc -s class show dev lo; echo '$ tc filter show dev lo'; tc filter show dev lo
  echo '$ ip -4 addr show dev lo'; ip -4 addr show dev lo
  for n in b1 b2 b3; do echo "\$ systemctl show se-ts-005-pricing@$n -p CPUQuotaPerSecUSec -p CPUUsageNSec -p MainPID"; systemctl show se-ts-005-pricing@$n -p CPUQuotaPerSecUSec -p CPUUsageNSec -p MainPID; done
  echo '$ systemctl cat se-ts-005-pricing@b1'; systemctl cat se-ts-005-pricing@b1 2>&1 | tail -6
  echo "\$ cat $E/pricing-b2.env"; cat $E/pricing-b2.env; echo "\$ cat $E/pricing_pool"; cat $E/pricing_pool
  echo '$ top -b -n 1 | head -12'; top -b -n 1 -w 120 | head -12
  echo "\$ timeout 6 tcpdump -nni lo -c 8 host $ip and port 9105"; timeout 6 tcpdump -nni lo -c 8 host "$ip" and port 9105 2>&1
  echo "\$ nc -vz -w 3 $ip 9105"; nc -vz -w 3 "$ip" 9105 2>&1
}
pool_without(){ cp $E/pricing_pool /root/pool.bak; grep -v "$1" /root/pool.bak > $E/pricing_pool; }
pool_back(){ cp /root/pool.bak $E/pricing_pool; rm -f /root/pool.bak; }
: > results.txt

echo "===== baseline (normal state, 60 s)"
bash $L start 4 > /dev/null; tc qdisc del dev lo root; sleep 60; ev "baseline" > baseline.txt 2>&1; bash $L reset

for n in 1 2 3 4; do
  echo "===== lab $n"; bash $L start $n
  case $n in
   1) sleep 40; ev "lab1 broken" > lab1_broken.txt 2>&1
      ck "lab1-broken" 1 1
      # wrong fix 1: take b3 out of the pool (symptom gone, capacity lost)
      pool_without 10.250.5.13; sleep 3; ck "lab1-wrong-pool" 1 1; pool_back
      # wrong fix 2: shorter connect timeout (fails faster, still fails)
      sed -i 's/^CONNECT_TIMEOUT_S=.*/CONNECT_TIMEOUT_S=0.3/' $E/api.env; systemctl restart se-ts-005-api; sleep 3
      ck "lab1-wrong-timeout" 1 1
      sed -i 's/^CONNECT_TIMEOUT_S=.*/CONNECT_TIMEOUT_S=3/' $E/api.env; systemctl restart se-ts-005-api
      # wrong fix 3: delete the whole lab table (the normal rule goes too)
      nft list table $T > /root/t.bak; nft delete table $T; sleep 3; ck "lab1-wrong-table" 1 1; nft -f /root/t.bak; rm -f /root/t.bak
      # right fix: delete only the leftover maintenance rule
      h=$(nft -a list chain $T input | awk '/OPS-3171/{print $NF}'); echo "deleting rule handle $h"; nft delete rule $T input handle "$h"
      sleep 3; ck "lab1-fixed" 1 0
      ev "lab1 fixed" > lab1_fixed.txt 2>&1 ;;
   2) sleep 40; ev "lab2 broken" 10.250.5.12 > lab2_broken.txt 2>&1
      ck "lab2-broken" 2 1
      # wrong fix 1: take b2 out of the pool
      pool_without 10.250.5.12; sleep 3; ck "lab2-wrong-pool" 2 1; pool_back
      # wrong fix 2: restart b2 without changing anything
      systemctl restart se-ts-005-pricing@b2; sleep 3; ck "lab2-wrong-restart" 2 1
      # wrong fix 3: right address in the file, but b2 not restarted
      sed -i 's/^LISTEN_ADDR=.*/LISTEN_ADDR=10.250.5.12/' $E/pricing-b2.env; ck "lab2-wrong-no-restart" 2 1
      # right fix: restart b2 so it listens on its service address
      systemctl restart se-ts-005-pricing@b2; sleep 3; ck "lab2-fixed" 2 0
      ev "lab2 fixed" 10.250.5.12 > lab2_fixed.txt 2>&1 ;;
   3) sleep 70; ev "lab3 broken" 10.250.5.11 > lab3_broken.txt 2>&1
      { for i in 1 2 3; do grep -h 'nr_throttled\|throttled_usec\|nr_periods' "/sys/fs/cgroup/system.slice/system-se\\x2dts\\x2d005\\x2dpricing.slice/se-ts-005-pricing@b$i.service/cpu.stat" 2>&1 | sed "s/^/b$i /"; done
        echo '$ systemctl status se-ts-005-pricing@b1 | head -12'; systemctl status se-ts-005-pricing@b1 --no-pager 2>&1 | head -12
        echo '$ ls /etc/systemd/system/se-ts-005-pricing@b1.service.d'; ls -l /etc/systemd/system/se-ts-005-pricing@b1.service.d; cat $DI; } > lab3_cgroup_broken.txt 2>&1
      ck "lab3-broken" 3 1
      # wrong fix 1: restart the orders API
      systemctl restart se-ts-005-api; sleep 5; ck "lab3-wrong-restart-api" 3 1
      # wrong fix 2: less work per request on b1
      sed -i 's/^WORK_MS=.*/WORK_MS=2/' $E/pricing-b1.env; systemctl restart se-ts-005-pricing@b1; sleep 5; ck "lab3-wrong-workms" 3 1
      sed -i 's/^WORK_MS=.*/WORK_MS=20/' $E/pricing-b1.env; systemctl restart se-ts-005-pricing@b1
      # wrong fix 3: take b1 out of the pool
      pool_without 10.250.5.11; sleep 3; ck "lab3-wrong-pool" 3 1; pool_back
      # right fix: remove the drop-in that was meant for the batch job, reload, restart b1
      rm -f $DI; systemctl daemon-reload; systemctl restart se-ts-005-pricing@b1; sleep 3; ck "lab3-fixed" 3 0
      ev "lab3 fixed" 10.250.5.11 > lab3_fixed.txt 2>&1 ;;
   4) sleep 40; ev "lab4 broken" > lab4_broken.txt 2>&1
      ck "lab4-broken" 4 1
      # wrong fix 1: restart pricing b3
      systemctl restart se-ts-005-pricing@b3; sleep 5; ck "lab4-wrong-restart-b3" 4 1
      # wrong fix 2: take b3 out of the pool
      pool_without 10.250.5.13; sleep 3; ck "lab4-wrong-pool" 4 1; pool_back
      # right fix: remove the leftover shaping on lo
      tc qdisc del dev lo root; sleep 3; ck "lab4-fixed" 4 0
      ev "lab4 fixed" > lab4_fixed.txt 2>&1 ;;
  esac
  bash $L reset
done
echo "===== start 3 with an untagged drop-in placed after setup"
mkdir -p "$(dirname $DI)"; printf '[Service]\n# site file\n' > $DI; h0=$(sha256sum $DI)
bash $L start 3 > own_start.tmp 2>&1; rc=$?; cat own_start.tmp; h1=$(sha256sum $DI)
if [[ $rc -eq 2 && "$h0" == "$h1" ]]; then v=OK; else v=NG; fi; echo "RESULT own-start3-unmarked expect=2 rc=$rc $v" | tee -a results.txt
rm -f $DI; rmdir "$(dirname $DI)"; systemctl daemon-reload
echo "===== no check when the lab number differs"
bash $L start 1 >/dev/null 2>&1; bash $L check 2 > wn.tmp 2>&1; rc=$?; cat wn.tmp
[[ $rc -eq 2 ]] && v=OK || v=NG; echo "RESULT wrong-number expect=2 rc=$rc $v" | tee -a results.txt
bash $L reset
echo "===== reset takes every lab change back"
bash $L start 1 >/dev/null 2>&1; bash $L reset >/dev/null 2>&1; nft list table $T > reset_nft.txt 2>&1
! grep -q OPS-3171 reset_nft.txt && grep -q 'no SSH' reset_nft.txt && v=OK || v=NG; echo "RESULT reset-lab1-rule expect=0 rc=0 $v" | tee -a results.txt
bash $L start 2 >/dev/null 2>&1; bash $L reset >/dev/null 2>&1
grep -qx 'LISTEN_ADDR=10.250.5.12' $E/pricing-b2.env && v=OK || v=NG; echo "RESULT reset-lab2-listen expect=0 rc=0 $v" | tee -a results.txt
bash $L start 3 >/dev/null 2>&1; bash $L reset >/dev/null 2>&1
[[ ! -e $DI && "$(systemctl show -p CPUQuotaPerSecUSec --value se-ts-005-pricing@b1)" == infinity ]] && v=OK || v=NG; echo "RESULT reset-lab3-dropin expect=0 rc=0 $v" | tee -a results.txt
bash $L start 4 >/dev/null 2>&1; bash $L reset >/dev/null 2>&1; tc qdisc show dev lo > reset_tc.txt
! grep -q htb reset_tc.txt && v=OK || v=NG; echo "RESULT reset-lab4-tc expect=0 rc=0 $v" | tee -a results.txt
echo DRIVE-DONE
