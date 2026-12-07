#!/bin/bash
# Boot a cloud image under KVM and run the SE-TS-001 lab verification end to end.
set -euo pipefail
OS=$1; W=$PWD/work; mkdir -p "$W" out; cd "$W"
case $OS in
  rocky)  URL=https://dl.rockylinux.org/pub/rocky/10/images/x86_64/Rocky-10-GenericCloud-Base.latest.x86_64.qcow2 ;;
  ubuntu) URL=https://cloud-images.ubuntu.com/resolute/current/resolute-server-cloudimg-amd64.img ;;
esac
curl -fsSL -o base.img "$URL"
qemu-img create -q -f qcow2 -F qcow2 -b base.img disk.qcow2 20G
ssh-keygen -q -t ed25519 -N "" -f key
cat > user-data <<EOC
#cloud-config
users:
  - name: lab
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys: [ "$(cat key.pub)" ]
runcmd:
  - touch /run/seed-done
EOC
printf 'instance-id: v1\nlocal-hostname: lab-%s\n' "$OS" > meta-data
cloud-localds seed.iso user-data meta-data
qemu-system-x86_64 -enable-kvm -machine q35 -cpu host -smp "$(nproc)" -m 4096 \
  -drive file=disk.qcow2,if=virtio -drive file=seed.iso,if=virtio,format=raw \
  -netdev user,id=n0,hostfwd=tcp::2222-:22 -device virtio-net-pci,netdev=n0 \
  -display none -serial file:"$W/console.log" -daemonize
S="ssh -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ServerAliveInterval=30 -i key -p 2222 lab@127.0.0.1"
for i in $(seq 90); do $S 'test -f /run/seed-done' 2>/dev/null && break; sleep 5; done
scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i key -P 2222 ../lab/lab.sh ../lab/cleanup.sh ../ci/drive.sh lab@127.0.0.1:~/
$S 'mkdir -p raw; cd raw; { cat /etc/os-release; uname -r; python3 -V; systemctl --version | head -1; nproc; lscpu | grep "Model name"; getenforce 2>/dev/null || true; } > versions.txt 2>&1'
$S 'cd raw; sudo SE_TS_ALLOW_SMALL=1 bash ~/lab.sh setup > setup.txt 2>&1; echo "setup rc=$?" >> setup.txt'
$S 'cd raw; sudo bash ~/drive.sh > drive.log 2>&1 || true'
$S 'cd raw; sudo bash ~/cleanup.sh -y > cleanup.txt 2>&1; echo "rc=$?" >> cleanup.txt
    { systemctl list-units "se-ts-*" --all --no-legend; sudo ls -d /opt/se-ts* /etc/se-ts* /var/lib/se-ts* /var/log/se-ts* /etc/systemd/system/se-ts* /run/systemd/system.control/se-ts* /var/log/private/se-ts* /var/lib/private/se-ts* 2>/dev/null; } > after_cleanup.txt
    sudo ausearch -m avc -ts today > selinux_avc.txt 2>&1 || true
    sudo chmod -R a+r .' 
$S 'tar czf - raw' | tar xzf - -C ../out
cp console.log ../out/raw/ || true
grep -E "^(=====|###|rc=)|Success|FAIL" ../out/raw/drive.log || true
