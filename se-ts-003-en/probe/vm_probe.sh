#!/bin/bash
set -euo pipefail
OS=$1; B=$PWD/se-ts-003-en/probe; W=$PWD/work; mkdir -p "$W" out; cd "$W"
case $OS in
  rocky)  URL=https://dl.rockylinux.org/pub/rocky/10/images/x86_64/Rocky-10-GenericCloud-Base.latest.x86_64.qcow2 ;;
  ubuntu) URL=https://cloud-images.ubuntu.com/resolute/current/resolute-server-cloudimg-amd64.img ;;
esac
curl -fsSL -o base.img "$URL"
qemu-img create -q -f qcow2 -F qcow2 -b base.img disk.qcow2 20G
ssh-keygen -q -t ed25519 -N "" -f key
printf '#cloud-config\nusers:\n  - name: lab\n    sudo: ALL=(ALL) NOPASSWD:ALL\n    shell: /bin/bash\n    ssh_authorized_keys: [ "%s" ]\nruncmd:\n  - touch /run/seed-done\n' "$(cat key.pub)" > user-data
printf 'instance-id: v1\nlocal-hostname: lab-%s\n' "$OS" > meta-data
cloud-localds seed.iso user-data meta-data
qemu-system-x86_64 -enable-kvm -machine q35 -cpu host -smp 4 -m 4096 -drive file=disk.qcow2,if=virtio -drive file=seed.iso,if=virtio,format=raw \
  -netdev user,id=n0,hostfwd=tcp::2222-:22 -device virtio-net-pci,netdev=n0 -display none -serial file:"$W/console.log" -daemonize
S="ssh -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i key -p 2222 lab@127.0.0.1"
for i in $(seq 90); do $S 'test -f /run/seed-done' 2>/dev/null && break; sleep 5; done
scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i key -P 2222 "$B/probe.sh" "$B/lat.py" "$B/../lab/lab.sh" lab@127.0.0.1:~/
$S 'sudo bash ~/probe.sh' | tee ../out/probe_$OS.txt
