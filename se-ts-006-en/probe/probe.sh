#!/bin/bash
# SE-TS-006 feasibility probe: loopback NFS, D state + load, fsfreeze, slice CPU quota
set -u
say(){ echo; echo "=== $*"; }
T0=$(date +%s); el(){ echo "t+$(( $(date +%s) - T0 ))s"; }
. /etc/os-release; echo "$PRETTY_NAME $(uname -r) nproc=$(nproc)"
say install
if command -v dnf >/dev/null; then dnf -y -q install nfs-utils e2fsprogs >/dev/null 2>&1; echo dnf rc=$?; SVC=nfs-server
else apt-get -qq update >/dev/null; DEBIAN_FRONTEND=noninteractive apt-get -y -qq install nfs-kernel-server >/dev/null 2>&1; echo apt rc=$?; SVC=nfs-kernel-server; fi
rpm -q nfs-utils 2>/dev/null; dpkg -l nfs-kernel-server 2>/dev/null | tail -1
say server
mkdir -p /srv/p6/export /srv/p6/old /mnt/p6 /mnt/p6old; echo hello > /srv/p6/export/a.txt; echo old > /srv/p6/old/b.txt
ip addr add 10.250.6.20/32 dev lo
printf '/srv/p6/export 127.0.0.1(rw,sync,no_subtree_check,no_root_squash)\n/srv/p6/old 10.250.6.20/32(rw,sync,no_subtree_check) 127.0.0.1(rw,sync,no_subtree_check)\n' > /etc/exports.d/p6.exports
systemctl enable --now $SVC; echo svc rc=$?; exportfs -ra; exportfs -v
getenforce 2>/dev/null
say mount
mount -t nfs4 -o hard,timeo=50,retrans=2,vers=4.2 127.0.0.1:/srv/p6/export /mnt/p6; echo m1 rc=$?
mount -t nfs4 -o hard,timeo=50,retrans=2,vers=4.2,clientaddr=10.250.6.20 10.250.6.20:/srv/p6/old /mnt/p6old; echo m2 rc=$?
mount | grep nfs4; cat /mnt/p6/a.txt /mnt/p6old/b.txt
cat /proc/loadavg
say "lab1: nft drop to 2049 from 127.0.0.1"
nft add table inet p6; nft add chain inet p6 in '{ type filter hook input priority -5; policy accept; }'
nft add rule inet p6 in ip saddr 127.0.0.1 tcp dport 2049 drop comment '"probe"'
for i in $(seq 12); do ( timeout -s KILL 600 cat /mnt/p6/a.txt >/dev/null; timeout -s KILL 600 sh -c 'echo x >> /mnt/p6/w.txt' ) & done
sleep 5; touch /mnt/p6/new.txt & sleep 60
el; cat /proc/loadavg; ps -eo state,pid,wchan:32,cmd | awk '$1=="D"' | head -8; echo "D count: $(ps -eo state= | grep -c D)"
top -bn1 | head -5
dmesg -T | grep -i "nfs" | tail -5
grep -E "some|full" /proc/pressure/io /proc/pressure/cpu
echo "--- stack of one D task"; P=$(ps -eo state=,pid= | awk '$1=="D"{print $2; exit}'); cat /proc/$P/stack 2>&1 | head -12
nfsstat -c 2>&1 | head -12
cat /proc/self/mountstats | grep -A3 "p6 " | head -8
say "lab1 fix: delete rule; time to recover"
nft flush table inet p6
for i in $(seq 60); do n=$(ps -eo state= | grep -c D); [ "$n" -eq 0 ] && break; sleep 5; done; el; echo "D after fix: $(ps -eo state= | grep -c D)"; cat /proc/loadavg
ls /mnt/p6; wait
say "lab3: retired server address removed"
ip addr del 10.250.6.20/32 dev lo
for i in $(seq 6); do timeout -s KILL 900 df -h >/dev/null 2>&1 & done
for i in $(seq 4); do timeout -s KILL 900 stat /mnt/p6old >/dev/null 2>&1 & done
sleep 60; el; cat /proc/loadavg; ps -eo state,pid,wchan:32,cmd | awk '$1=="D"' | head -6; echo "D count: $(ps -eo state= | grep -c D)"
dmesg -T | grep -i "not responding" | tail -3
echo "--- df -l and df -x nfs4 (should not hang)"; timeout 10 df -h -x nfs4 -x nfs >/dev/null; echo "df -x rc=$?"; timeout 10 df -l >/dev/null; echo "df -l rc=$?"
echo "--- findmnt (should not hang)"; timeout 10 findmnt -t nfs4; echo rc=$?
echo "--- kill -9 a D df"; P=$(pgrep -x df | head -1); kill -9 $P; sleep 3; ps -o state=,pid= -p $P; echo "after kill: $(pgrep -xc df)"
echo "--- umount -l"; timeout 20 umount -l /mnt/p6old; echo "umount -l rc=$?"; mount | grep -c p6old
pkill -9 -x df; pkill -9 -x stat; sleep 5; echo "D after umount -l + kill: $(ps -eo state= | grep -c D)"; cat /proc/loadavg
timeout 10 df -h >/dev/null; echo "df after rc=$?"
say "lab2: fsfreeze on loop ext4"
truncate -s 200M /srv/p6/img; mkfs.ext4 -q -F /srv/p6/img; mkdir -p /srv/p6/data; mount -o loop /srv/p6/img /srv/p6/data; echo m rc=$?
fsfreeze -f /srv/p6/data; echo freeze rc=$?
for i in $(seq 8); do timeout -s KILL 300 sh -c "echo y >> /srv/p6/data/f$i" & done
timeout 5 cat /srv/p6/data/f1 >/dev/null 2>&1; echo "read while frozen rc=$?"
sleep 30; el; cat /proc/loadavg; ps -eo state,pid,wchan:32,cmd | awk '$1=="D"' | head -4; echo "D count: $(ps -eo state= | grep -c D)"
cat /proc/self/mountinfo | grep p6/data; grep -i frozen /proc/fs/ext4/*/options 2>/dev/null | head -2
echo "--- how to see frozen?"; P=$(ps -eo state=,pid= | awk '$1=="D"{print $2; exit}'); cat /proc/$P/stack 2>&1 | head -6
fsfreeze -u /srv/p6/data; echo unfreeze rc=$?; sleep 3; echo "D after: $(ps -eo state= | grep -c D)"; wait
say "lab4: service in a slice with CPUQuota"
mkdir -p /etc/systemd/system/p6batch.slice.d
printf '[Slice]\nCPUQuota=20%%\n' > /etc/systemd/system/p6batch.slice.d/q.conf
cat > /usr/local/bin/p6spin.py <<'PY'
import threading,time
def w():
    while True:
        s=time.time()
        while time.time()-s<0.05: pass
        time.sleep(0.01)
for i in range(16): threading.Thread(target=w,daemon=True).start()
while True: time.sleep(60)
PY
printf '[Service]\nExecStart=/usr/bin/python3 /usr/local/bin/p6spin.py\nSlice=p6batch.slice\n' > /etc/systemd/system/p6spin.service
systemctl daemon-reload; systemctl start p6spin; sleep 70; el
cat /proc/loadavg; top -bn1 | head -4; ps -eLo state= | sort | uniq -c
CG=$(systemctl show -p ControlGroup --value p6spin); cat /sys/fs/cgroup/p6batch.slice/cpu.max /sys/fs/cgroup/p6batch.slice/cpu.stat | head -8
grep . /proc/pressure/cpu; cat /sys/fs/cgroup$CG/cpu.pressure
systemctl stop p6spin
say done; el
