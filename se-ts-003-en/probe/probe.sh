#!/bin/bash
# probe for SE-TS-003 lab design: what block-device emulation and I/O tools exist on the VM
exec 2>&1
. /etc/os-release; echo "OS=$PRETTY_NAME kernel=$(uname -r) nproc=$(nproc)"
echo "--- block devs"; lsblk -o NAME,TYPE,SIZE,ROTA,SCHED,MOUNTPOINT; for d in /sys/block/*/queue/scheduler; do echo "$d: $(cat $d)"; done
echo "--- fs"; df -hT / ; findmnt -no FSTYPE,OPTIONS /
echo "--- cgroup"; cat /sys/fs/cgroup/cgroup.controllers; cat /sys/fs/cgroup/cgroup.subtree_control; ls /sys/fs/cgroup/io.cost.qos 2>&1; ls /sys/fs/cgroup/system.slice/io.* 2>&1 | head
echo "--- psi io"; cat /proc/pressure/io
if command -v dnf >/dev/null; then
  echo "--- dnf"; dnf -q -y install sysstat iotop-c iotop fio >/dev/null 2>&1; rpm -q sysstat iotop-c iotop fio
  dnf -q repoquery --whatprovides '*/null_blk.ko*' '*/scsi_debug.ko*' '*/dm-delay.ko*' '*/dm-flakey.ko*' 2>&1 | head
  dnf -q -y install kernel-modules-extra-$(uname -r) >/dev/null 2>&1; rpm -q kernel-modules-extra kernel-modules-internal
else
  echo "--- apt"; export DEBIAN_FRONTEND=noninteractive; apt-get -qq update >/dev/null; apt-get -qq -y install sysstat iotop-c fio >/dev/null 2>&1; dpkg -l sysstat iotop-c fio 2>&1 | grep ^ii
  apt-get -qq -y install linux-modules-extra-$(uname -r) >/dev/null 2>&1; dpkg -l "linux-modules-extra-$(uname -r)" 2>&1 | grep ^ii
fi
echo "--- modules"; for m in null_blk scsi_debug dm_delay dm_flakey dm_dust loop brd bfq; do printf '%s: ' $m; modinfo -n $m 2>&1 | head -1; done
echo "--- null_blk test"; modprobe null_blk nr_devices=0 2>&1 && ls /sys/kernel/config/nullb 2>&1; mount | grep -q configfs || mount -t configfs none /sys/kernel/config
if [ -d /sys/kernel/config/nullb ]; then
  cat /sys/kernel/config/nullb/features
  d=/sys/kernel/config/nullb/nb0; mkdir $d; echo 1024 > $d/size; echo 1 > $d/memory_backed; echo 2 > $d/irqmode; echo 2000000 > $d/completion_nsec; echo 4 > $d/hw_queue_depth; echo 512 >$d/blocksize; echo 1 > $d/power; lsblk /dev/nullb0; cat /sys/block/nullb0/queue/scheduler
  mkfs.xfs -q /dev/nullb0 && mkdir -p /mnt/nb && mount /dev/nullb0 /mnt/nb && echo MOUNT-OK
  dd if=/dev/zero of=/mnt/nb/f bs=4k count=500 oflag=dsync 2>&1 | tail -1
  iostat -x nullb0 1 2 | tail -4
  umount /mnt/nb; echo 0 > $d/power; rmdir $d
fi
echo "--- scsi_debug test"; modprobe scsi_debug dev_size_mb=256 ndelay=2000000 max_queue=4 2>&1 && sleep 2 && lsblk -S | grep -i debug; rmmod scsi_debug 2>&1
echo "--- dm-delay test"; truncate -s 256M /var/tmp/p.img; L=$(losetup -f --show /var/tmp/p.img); echo "0 $(blockdev --getsz $L) delay $L 0 20" | dmsetup create pdelay 2>&1 && dd if=/dev/zero of=/dev/mapper/pdelay bs=4k count=50 oflag=direct 2>&1 | tail -1; dmsetup remove pdelay 2>&1
echo "--- io.max on loop"; mkfs.xfs -q -f $L; mkdir -p /mnt/lp; mount $L /mnt/lp; MM=$(lsblk -dno MAJ:MIN $L | tr -d ' ')
systemd-run --wait -q -p "IOWriteIOPSMax=$L 100" dd if=/dev/zero of=/mnt/lp/f bs=4k count=300 oflag=direct 2>&1 | tail -1
systemd-run --wait -q -p "IOWriteBandwidthMax=/mnt/lp 2M" dd if=/dev/zero of=/mnt/lp/g bs=1M count=10 oflag=direct 2>&1 | tail -1
umount /mnt/lp; losetup -d $L; rm -f /var/tmp/p.img
echo "--- ionice/bfq"; modprobe bfq 2>&1; cat /sys/block/vda/queue/scheduler
echo "--- swap"; swapon --show; echo PROBE-DONE
