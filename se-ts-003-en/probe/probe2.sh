#!/bin/bash
exec 2>&1
H=/home/lab
. /etc/os-release
if command -v dnf >/dev/null; then dnf -q -y install sysstat iotop-c kernel-modules-extra-$(uname -r) >/dev/null 2>&1; else DEBIAN_FRONTEND=noninteractive apt-get -qq update; DEBIAN_FRONTEND=noninteractive apt-get -qq -y install sysstat iotop-c >/dev/null 2>&1; fi
modprobe scsi_debug dev_size_mb=448 ndelay=5000000 max_queue=2 || exit 1
sleep 3; D=$(lsblk -dnSo NAME,MODEL | awk '$2=="scsi_debug"{print $1}'); echo "DEV=$D"; ls /sys/bus/pseudo/drivers/scsi_debug/
cat /sys/block/$D/queue/scheduler /sys/block/$D/queue/max_sectors_kb /sys/block/$D/queue/nr_requests /sys/block/$D/device/timeout /sys/block/$D/queue/rotational
echo 64 > /sys/block/$D/queue/max_sectors_kb
mkfs.xfs -q -f /dev/$D && mkdir -p /srv/d && mount /dev/$D /srv/d && df -h /srv/d
mkdir -p /srv/d/data; for i in $(seq 1 30); do head -c 5M /dev/urandom > /srv/d/data/f$i; done; sync; echo 3 > /proc/sys/vm/drop_caches
run(){ echo "### $1"; }
lat(){ systemd-run -q --wait --collect "$@" python3 $H/lat.py /srv/d/journal 13 ${SECS:-30} ${WS:-0}; }
backup(){ systemd-run -q --collect --unit=pbk "$@" bash -c 'tar cf /srv/d/backup.tar -C /srv/d data && sync /srv/d/backup.tar; rm -f /srv/d/backup.tar'; }
run "L0 baseline"; lat -p StandardOutput=journal+console | tail -3 ; SECS=15 lat --pipe 2>&1 | tail -3
run "L1 backup same volume"; echo 3 > /proc/sys/vm/drop_caches; T=$(date +%s); backup; (iostat -xz $D 5 3 | grep -E "Device|$D" > /tmp/io1.txt; vmstat 5 3 > /tmp/vm1.txt) & SECS=30 lat --pipe; wait; cat /tmp/io1.txt /tmp/vm1.txt; while systemctl is-active -q pbk; do sleep 1; done; echo "backup took $(( $(date +%s)-T ))s"
run "L1 with bandwidth limit 4M"; echo 3 > /proc/sys/vm/drop_caches; T=$(date +%s); backup -p "IOReadBandwidthMax=/dev/$D 4M" -p "IOWriteBandwidthMax=/dev/$D 4M"; SECS=30 lat --pipe; systemctl show pbk -p ControlGroup; cat /sys/fs/cgroup/system.slice/pbk.service/io.max 2>&1; while systemctl is-active -q pbk; do sleep 1; done; echo "backup took $(( $(date +%s)-T ))s"
run "L1 with ionice idle"; echo 3 > /proc/sys/vm/drop_caches; T=$(date +%s); backup -p IOSchedulingClass=idle; SECS=30 lat --pipe; while systemctl is-active -q pbk; do sleep 1; done; echo "backup took $(( $(date +%s)-T ))s"
run "L1 ionice idle + bfq"; echo bfq > /sys/block/$D/queue/scheduler; echo 3 > /proc/sys/vm/drop_caches; T=$(date +%s); backup -p IOSchedulingClass=idle; SECS=30 lat --pipe; while systemctl is-active -q pbk; do sleep 1; done; echo "backup took $(( $(date +%s)-T ))s"; echo none > /sys/block/$D/queue/scheduler
run "L2 slow tier 25ms q1"; echo 25000000 > /sys/bus/pseudo/drivers/scsi_debug/ndelay; echo 1 > /sys/bus/pseudo/drivers/scsi_debug/max_queue; cat /sys/bus/pseudo/drivers/scsi_debug/{ndelay,max_queue}; (iostat -xz $D 5 3 | grep -E "Device|$D" > /tmp/io2.txt) & SECS=30 lat --pipe; wait; cat /tmp/io2.txt
run "L2 slow tier 12ms q1"; echo 12000000 > /sys/bus/pseudo/drivers/scsi_debug/ndelay; SECS=20 lat --pipe
echo 5000000 > /sys/bus/pseudo/drivers/scsi_debug/ndelay; echo 2 > /sys/bus/pseudo/drivers/scsi_debug/max_queue
run "L3 swap"; fallocate -l 1G /var/tmp/sw && chmod 600 /var/tmp/sw && mkswap -q /var/tmp/sw && swapon /var/tmp/sw && swapon --show
(sleep 20; vmstat 5 3 > /tmp/vm3.txt; iostat -xz 5 2 | grep -E "Device|vda|$D" > /tmp/io3.txt) & SECS=45 WS=300 lat --pipe -p MemoryHigh=200M -p MemoryMax=600M ; wait; cat /tmp/vm3.txt /tmp/io3.txt
run "L3 fixed MemoryHigh 512M"; SECS=30 WS=300 lat --pipe -p MemoryHigh=512M -p MemoryMax=600M
swapoff /var/tmp/sw; rm -f /var/tmp/sw
run "L4 timeouts"; echo 6 > /sys/block/$D/device/timeout; echo 150 > /sys/bus/pseudo/drivers/scsi_debug/every_nth; echo 4 > /sys/bus/pseudo/drivers/scsi_debug/opts; T=$(date '+%F %T'); SECS=40 lat --pipe; echo 0 > /sys/bus/pseudo/drivers/scsi_debug/opts; echo 0 > /sys/bus/pseudo/drivers/scsi_debug/every_nth
journalctl -k --since "$T" --no-pager | tail -25; iostat -x $D | tail -2; cat /sys/block/$D/device/state; cat /sys/block/$D/device/ioerr_cnt /sys/block/$D/device/iotmo_cnt 2>&1
run "L4 medium error"; echo 2 > /sys/bus/pseudo/drivers/scsi_debug/opts 2>&1; cat /sys/bus/pseudo/drivers/scsi_debug/opts; echo 0 > /sys/bus/pseudo/drivers/scsi_debug/opts
ls /sys/kernel/debug/scsi_debug/ 2>&1 | head
umount /srv/d; rmmod scsi_debug; echo PROBE2-DONE
