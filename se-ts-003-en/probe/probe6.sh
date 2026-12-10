#!/bin/bash
# probe 6: lab 3 MemoryHigh 240M / 256M / 280M with swap on the data volume
exec 2>&1
L=/home/lab/lab.sh; LL=/var/log/se-ts-003-load/load.log
bash $L setup | tail -1
d(){ findmnt -rno SOURCE /srv/se-ts-lab-003 | sed 's#/dev/##'; }
since(){ awk -v t=$1 -F'[= ]' '$1=="epoch" && $2>=t' $LL | awk '{print $1, $6, $8, $9, $12, $13, $14, $15, $16}'; }
ios(){ iostat -xz 5 2 | grep -E "^($(d)) " | tail -1; }
for h in 240M 256M 280M 300M; do
  echo "################ lab 3 MemoryHigh=$h"; LAB3_HIGH=$h bash $L start 3 | tail -1; t=$(date +%s)
  sleep 100; echo "== broken"; since $t; ios; vmstat 5 2 | tail -1; swapon --show --noheadings
  p=$(systemctl show -p MainPID --value se-ts-003-api); a=$(awk '{print $12}' /proc/$p/stat); sleep 10; echo "majflt/s $(( ($(awk '{print $12}' /proc/$p/stat)-a)/10 ))"
  grep high /sys/fs/cgroup/system.slice/se-ts-003-api.service/memory.events
  bash $L reset | tail -1
done
bash $L cleanup -y | tail -1; echo PROBE6-DONE
