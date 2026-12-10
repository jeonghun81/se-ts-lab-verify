#!/bin/bash
exec 2>&1
L=/home/lab/lab.sh; LL=/var/log/se-ts-003-load/load.log; BK=se-ts-003-backup
bash $L setup | tail -3
d(){ findmnt -rno SOURCE /srv/se-ts-lab-003 | sed 's#/dev/##'; }
show(){ echo "--- load.log"; tail -n "${1:-6}" $LL | awk '{print $1, $6, $8, $9, $12, $13, $14, $15, $16}'; }
ios(){ iostat -xz 5 2 | grep -E "^($(d)|vda) " | tail -2; }
echo "=== cache_type/sched"; cat /sys/block/$(d)/device/scsi_disk/*/cache_type /sys/block/$(d)/queue/{scheduler,nr_requests,max_sectors_kb}
for n in 1 2 3 4; do
  echo "################ lab $n"; bash $L start $n | tail -3
  sleep 25; echo "baseline-ish:"; ios
  case $n in
   1) for fix in none idle weight bw6; do
        D=/etc/systemd/system/$BK.service.d; mkdir -p $D
        case $fix in idle) printf '[Service]\nIOSchedulingClass=idle\n' > $D/50-x.conf;; weight) printf '[Service]\nIOWeight=10\n' > $D/50-x.conf;; bw6) printf '[Service]\nIOReadBandwidthMax=/srv/se-ts-lab-003 6M\nIOWriteBandwidthMax=/srv/se-ts-lab-003 6M\n' > $D/50-x.conf;; esac
        systemctl daemon-reload; systemctl stop se-ts-003-backup.timer; while systemctl is-active -q $BK; do sleep 1; done
        t=$(date +%s); systemctl start --no-block $BK; sleep 3; echo "== fix=$fix during backup"; ios
        while systemctl is-active -q $BK; do sleep 1; done; sleep 12; echo "took $(( $(date +%s)-t ))s"; tail -1 /var/log/se-ts-003-backup/backup.log
        awk -v t=$t -F'[= ]' '$1=="epoch" && $2>=t' $LL | awk '{print $1, $6, $8, $9, $12, $13, $14, $15, $16}'
        rm -f "${D:?}/50-x.conf"; rmdir "$D"; systemctl daemon-reload
      done ;;
   2) sleep 60; ios; show 6
      for t in 25000000 30000000; do echo $t > /sys/bus/pseudo/drivers/scsi_debug/ndelay; echo "== ndelay $t"; sleep 40; show 3; done
      bash $L volume tier standard >/dev/null; sleep 30; echo "== standard"; show 3; ios ;;
   3) sleep 60; ios; vmstat 5 2; show 6; sed -i 's/^MemoryHigh=.*/MemoryHigh=512M/' /etc/systemd/system/se-ts-003-api.service.d/40-memory.conf; systemctl daemon-reload; systemctl restart se-ts-003-api; sleep 40; echo "== fixed"; show 3 ;;
   4) sleep 60; ios; show 6; sed -i 's/^AUDIT_MODE=.*/AUDIT_MODE=batch/' /etc/se-ts-lab-003/api.env; systemctl restart se-ts-003-api; sleep 40; echo "== fixed"; show 3; ios ;;
  esac
  bash $L reset | tail -1
done
echo "=== baseline (reset, start api+load only, 40 s)"; systemctl start se-ts-003-api se-ts-003-load; sleep 45; show 3; ios
bash $L cleanup -y | tail -2; echo PROBE4-DONE
