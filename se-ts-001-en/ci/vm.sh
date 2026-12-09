#!/bin/bash
# Boot a cloud image under KVM and run the SE-TS-001 English edition (en-0.1) acceptance test end to end.
# Run from the repository root: VCPU=4 bash se-ts-001-en/ci/vm.sh rocky|ubuntu
set -euo pipefail
OS=$1; R=$PWD/se-ts-001-en; W=$PWD/work; mkdir -p "$W" out; cd "$W"
case $OS in
  rocky)  URL=https://dl.rockylinux.org/pub/rocky/10/images/x86_64/Rocky-10-GenericCloud-Base.latest.x86_64.qcow2 ;;
  ubuntu) URL=https://cloud-images.ubuntu.com/resolute/current/resolute-server-cloudimg-amd64.img ;;
esac
curl -fsSL -o base.img "$URL"; sha256sum base.img > image.sha256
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
VCPU=${VCPU:-4}
qemu-system-x86_64 -enable-kvm -machine q35 -cpu host -smp "$VCPU" -m 4096 \
  -drive file=disk.qcow2,if=virtio -drive file=seed.iso,if=virtio,format=raw \
  -netdev user,id=n0,hostfwd=tcp::2222-:22 -device virtio-net-pci,netdev=n0 \
  -display none -serial file:"$W/console.log" -daemonize
S="ssh -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ServerAliveInterval=30 -i key -p 2222 lab@127.0.0.1"
for i in $(seq 90); do $S 'test -f /run/seed-done' 2>/dev/null && break; sleep 5; done
scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i key -P 2222 \
  "$R/lab/lab.sh" "$R/lab/restore.sh" "$R/ci/drive.sh" "$R/ci/b01.sh" "$R/ci/rx_vm.py" "$R/ci/restore_test.sh" lab@127.0.0.1:~/
$S 'mkdir -p raw; cd raw; sha256sum ~/lab.sh ~/restore.sh ~/drive.sh ~/b01.sh ~/rx_vm.py ~/restore_test.sh > scripts.sha256
    { cat /etc/os-release; uname -r; python3 -V; systemctl --version | head -1; echo "nproc=$(nproc)"; lscpu | grep "Model name"; free -m; getenforce 2>/dev/null || true;
      echo "--- perf_event_paranoid"; cat /proc/sys/kernel/perf_event_paranoid; } > versions.txt 2>&1'
$S 'cd raw; sudo bash ~/b01.sh preflight > b01_preflight.txt 2>&1; echo "rc=$?" >> b01_preflight.txt'
$S 'cd raw; sudo bash ~/lab.sh setup > setup.txt 2>&1; echo "setup rc=$?" >> setup.txt'
$S 'cd raw; sudo bash ~/drive.sh > drive.log 2>&1; echo "drive rc=$?" >> drive.log'
$S 'cd raw; sudo bash ~/b01.sh cleanup > b01_cleanup.txt 2>&1; echo "rc=$?" >> b01_cleanup.txt
    sudo bash ~/restore_test.sh > restore_test.txt 2>&1; echo "rc=$?" >> restore_test.txt
    sudo ausearch -m avc -ts today > selinux_avc.txt 2>&1 || true
    sudo chmod -R a+r .'
$S 'tar czf - raw' | tar xzf - -C ../out
cp console.log image.sha256 ../out/raw/ || true
grep -hE "^RESULT" ../out/raw/*.txt ../out/raw/drive.log || true
