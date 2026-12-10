#!/bin/bash
# boots a cloud image with KVM and runs the SE-TS-003 en-0.1 acceptance test end to end.
# Usage: VCPU=4 MEM=4096 bash se-ts-003-en/ci/vm.sh rocky|ubuntu   (from the repo root)
set -euo pipefail
OS=$1; B=$PWD/se-ts-003-en; W=$PWD/work; mkdir -p "$W" out; cd "$W"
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
VCPU=${VCPU:-4}; MEM=${MEM:-4096}
qemu-system-x86_64 -enable-kvm -machine q35 -cpu host -smp "$VCPU" -m "$MEM" \
  -drive file=disk.qcow2,if=virtio -drive file=seed.iso,if=virtio,format=raw \
  -netdev user,id=n0,hostfwd=tcp::2222-:22 -device virtio-net-pci,netdev=n0 \
  -display none -serial file:"$W/console.log" -daemonize
S="ssh -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ServerAliveInterval=30 -i key -p 2222 lab@127.0.0.1"
for i in $(seq 90); do $S 'test -f /run/seed-done' 2>/dev/null && break; sleep 5; done
scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i key -P 2222 "$B/lab/lab.sh" "$B/lab/cleanup.sh" "$B/ci/drive.sh" "$B/ci/safety.sh" lab@127.0.0.1:~/
$S 'mkdir -p raw; cd raw; sha256sum ~/lab.sh ~/cleanup.sh ~/drive.sh ~/safety.sh > scripts.sha256
    { cat /etc/os-release; uname -r; python3 -V; systemctl --version | head -1; echo "nproc=$(nproc)"; lscpu | grep "Model name"; free -m; swapon --show; getenforce 2>/dev/null || true;
      echo "--- cgroup"; stat -fc %T /sys/fs/cgroup; cat /sys/fs/cgroup/cgroup.controllers; echo "--- psi io"; cat /proc/pressure/io 2>&1; echo "--- sysstat"; iostat -V 2>&1 | head -1; echo "--- sched vda"; cat /sys/block/vda/queue/scheduler;
      echo "--- oomd"; systemctl is-active systemd-oomd 2>&1; echo "--- procps"; free -V; ps -V; echo "--- fs"; df -hT / /var/lib; } > versions.txt 2>&1'
$S 'cd raw; sudo bash ~/safety.sh preflight > safety_preflight.txt 2>&1; echo "rc=$?" >> safety_preflight.txt'
$S 'cd raw; sudo bash ~/lab.sh setup > setup.txt 2>&1; echo "setup rc=$?" >> setup.txt; sudo cat /var/lib/se-ts-lab-003/installed > setup_installed.txt 2>&1; sudo bash ~/lab.sh version >> setup_installed.txt'
$S "cd raw; sudo SYMPTOM_WAIT=${SYMPTOM_WAIT:-100} bash ~/drive.sh > drive.log 2>&1; echo \"drive rc=\$?\" >> drive.log"
$S 'cd raw; sudo bash ~/safety.sh cleanup > safety_cleanup.txt 2>&1; echo "rc=$?" >> safety_cleanup.txt
    sudo ausearch -m avc -ts today > selinux_avc.txt 2>&1 || true
    sudo chmod -R a+r .'
$S 'tar czf - raw' | tar xzf - -C ../out
cp console.log image.sha256 ../out/raw/ || true
grep -h "^RESULT" ../out/raw/safety_preflight.txt ../out/raw/results.txt ../out/raw/safety_cleanup.txt || true
bash "$B/ci/gate.sh" ../out/raw | tee ../out/raw/gate.txt
