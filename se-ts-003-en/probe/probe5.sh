#!/bin/bash
# probe 5: read-heavy backup (cache dropped), economy 40/50/60 ms, swap on the data volume, audit lines 10/20/30
exec 2>&1
L=/home/lab/lab.sh; LL=/var/log/se-ts-003-load/load.log; BK=se-ts-003-backup; E=/etc/se-ts-lab-003/api.env
bash $L setup | tail -2
d(){ findmnt -rno SOURCE /srv/se-ts-lab-003 | sed 's#/dev/##'; }
show(){ echo "--- load.log"; tail -n "${1:-6}" $LL | awk '{print $1, $6, $8, $9, $12, $13, $14, $15, $16}'; }
since(){ awk -v t=$1 -F'[= ]' '$1=="epoch" && $2>=t' $LL | awk '{print $1, $6, $8, $9, $12, $13, $14, $15, $16}'; }
ios(){ iostat -xz 5 2 | grep -E "^($(d)|vda) " | tail -2; }
for n in 1 2 3 4; do
  echo "################ lab $n"; bash $L start $n | tail -1
  sleep 25
  case $n in
   1) for fix in none idle weight bw6; do
        D=/etc/systemd/system/$BK.service.d; mkdir -p $D
        case $fix in idle) printf '[Service]\nIOSchedulingClass=idle\n' > $D/50-x.conf;; weight) printf '[Service]\nIOWeight=10\n' > $D/50-x.conf;; bw6) printf '[Service]\nIOReadBandwidthMax=/srv/se-ts-lab-003 6M\nIOWriteBandwidthMax=/srv/se-ts-lab-003 6M\n' > $D/50-x.conf;; esac
        systemctl daemon-reload; systemctl stop se-ts-003-backup.timer; while systemctl is-active -q $BK; do sleep 1; done
        sleep 10; t=$(date +%s); systemctl start --no-block $BK; sleep 3; echo "== fix=$fix during backup"; ios
        while systemctl is-active -q $BK; do sleep 1; done; sleep 12; echo "took $(( $(date +%s)-t ))s"; tail -1 /var/log/se-ts-003-backup/backup.log
        since $t
        rm -f "${D:?}/50-x.conf"; rmdir "$D"; systemctl daemon-reload
      done ;;
   2) for ms in 40 50 60; do
        TIER_NS_economy=${ms}000000 bash $L volume tier economy | tail -1; t=$(date +%s); sleep 60; echo "== economy ${ms}ms"; since $t; ios
      done
      t=$(date +%s); bash $L volume tier standard | tail -1; sleep 30; echo "== standard"; since $t ;;
   3) sleep 60; ios; vmstat 5 2; swapon --show; show 6
      p=$(systemctl show -p MainPID --value se-ts-003-api); echo "majflt $(awk '{print $12}' /proc/$p/stat)"; sleep 10; echo "majflt+10s $(awk '{print $12}' /proc/$p/stat)"
      cat /sys/fs/cgroup/system.slice/se-ts-003-api.service/memory.events
      sed -i 's/^MemoryHigh=.*/MemoryHigh=512M/' /etc/systemd/system/se-ts-003-api.service.d/40-memory.conf; systemctl daemon-reload; systemctl restart se-ts-003-api; t=$(date +%s); sleep 45; echo "== fixed"; since $t ;;
   4) for a in 10 20 30; do
        sed -i '/^AUDIT_LINES=/d' $E; echo "AUDIT_LINES=$a" >> $E; systemctl restart se-ts-003-api; t=$(date +%s); sleep 50; echo "== audit lines $a"; since $t; ios
      done
      sed -i 's/^AUDIT_MODE=.*/AUDIT_MODE=batch/' $E; systemctl restart se-ts-003-api; t=$(date +%s); sleep 40; echo "== fixed (batch, last lines value)"; since $t; ios ;;
  esac
  bash $L reset | tail -1
done
bash $L cleanup -y | tail -2; echo PROBE5-DONE
