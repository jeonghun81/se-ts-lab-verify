#!/bin/bash
exec 2>&1
H=/home/lab
if command -v dnf >/dev/null; then dnf -q -y install sysstat iotop-c kernel-modules-extra-$(uname -r) >/dev/null 2>&1; else DEBIAN_FRONTEND=noninteractive apt-get -qq update; DEBIAN_FRONTEND=noninteractive apt-get -qq -y install sysstat iotop-c >/dev/null 2>&1; fi
SD=/sys/bus/pseudo/drivers/scsi_debug
for cfg in "1000000 1 32 128" "1000000 1 64 256"; do
set -- $cfg; NDELAY=$1; MQ=$2; MSK=$3; NR=$4
echo "################ ndelay=$NDELAY max_queue=$MQ max_sectors_kb=$MSK nr_requests=$NR"
modprobe scsi_debug dev_size_mb=448 ndelay=$NDELAY max_queue=$MQ statistics=1 || exit 1
sleep 3; D=$(lsblk -dnSo NAME,MODEL | awk '$2=="scsi_debug"{print $1}')
echo none > /sys/block/$D/queue/scheduler; echo $MSK > /sys/block/$D/queue/max_sectors_kb; echo $NR > /sys/block/$D/queue/nr_requests; cat /sys/block/$D/queue/{scheduler,max_sectors_kb,nr_requests}
mkfs.xfs -q -f /dev/$D && mkdir -p /srv/d && mount /dev/$D /srv/d
mkdir -p /srv/d/data; for i in $(seq 1 30); do head -c 5M /dev/urandom > /srv/d/data/f$i; done; sync; echo 3 > /proc/sys/vm/drop_caches
lat(){ systemd-run -q --wait --collect --pipe "$@" python3 $H/lat.py /srv/d/journal 13 ${SECS:-30} ${WS:-0}; }
backup(){ systemd-run -q --collect --unit=pbk "$@" bash -c 'tar cf /srv/d/backup.tar -C /srv/d data && sync /srv/d/backup.tar; rm -f /srv/d/backup.tar'; }
bk(){ echo "### L1 $*"; echo 3 > /proc/sys/vm/drop_caches; T=$(date +%s); backup "$@"; (iostat -xz $D 5 2 | grep -E "^$D" > /tmp/io.txt) & SECS=30 lat; wait; cat /tmp/io.txt; while systemctl is-active -q pbk; do sleep 1; done; echo "backup took $(( $(date +%s)-T ))s"; }
echo "### L0"; SECS=10 lat
bk
bk -p "IOReadBandwidthMax=/dev/$D 6M" -p "IOWriteBandwidthMax=/dev/$D 6M"
bk -p IOSchedulingClass=idle
echo bfq > /sys/block/$D/queue/scheduler; bk -p IOSchedulingClass=idle; echo none > /sys/block/$D/queue/scheduler
bk -p IOWeight=10
for nd in 4000000 8000000; do echo "### L2 ndelay=$nd"; echo $nd > $SD/ndelay; (iostat -xz $D 5 2 | grep -E "^$D" > /tmp/io.txt) & SECS=30 lat; wait; cat /tmp/io.txt; done; echo $NDELAY > $SD/ndelay
echo "### L4 fsync x5 per op"; cat > /tmp/l4.py <<'PY'
import os,time,sys
fd=os.open('/srv/d/audit',os.O_WRONLY|os.O_CREAT|os.O_APPEND,0o644); t_end=time.time()+30; win=[]; w0=time.time(); nxt=time.time()
while time.time()<t_end:
    t=time.time()
    for i in range(5): os.write(fd,b'audit line '*8+b'\n'); os.fsync(fd)
    win.append(time.time()-t)
    if time.time()-w0>=5:
        w=sorted(win);n=len(w);print(f"{time.strftime('%T')} n={n} p50={w[n//2]*1000:.1f}ms p95={w[int(n*.95)]*1000:.1f}ms max={w[-1]*1000:.1f}ms",flush=True);win=[];w0=time.time()
    nxt+=1/13;d=nxt-time.time()
    if d>0: time.sleep(d)
    else: nxt=time.time()
PY
(iostat -xz $D 5 2 | grep -E "^$D" > /tmp/io.txt) & systemd-run -q --wait --collect --pipe python3 /tmp/l4.py; wait; cat /tmp/io.txt
umount /srv/d; rmmod scsi_debug
done
echo "### delayacct"; sysctl kernel.task_delayacct; echo PROBE3-DONE
