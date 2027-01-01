#!/usr/bin/env bash
set -euo pipefail
UBUNTU="${UBUNTU:?}"
IMG="ubuntu-${UBUNTU}-server-cloudimg-amd64.img"
URL="https://cloud-images.ubuntu.com/releases/${UBUNTU}/release"
W=/var/tmp/vm
mkdir -p "$W/seed"
cd "$W"
say() { echo "== $(date +%T) $*"; }
vm() { ssh -i key -p 2222 -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5 -o ServerAliveInterval=10 -o ServerAliveCountMax=6 root@127.0.0.1 "$@" </dev/null; }
fetch() {
    local sum
    sum="$(curl -fsSL --retry 3 "$URL/SHA256SUMS" | awk -v f="*$IMG" '$2 == f {print $1}')"
    [ -n "$sum" ] || { echo "SHA256SUMS 裡沒有 $IMG" >&2; exit 1; }
    if ! sha256sum -c <<<"$sum  /cache/$IMG" >/dev/null 2>&1; then
        curl -fsSL --retry 3 -o "$W/$IMG" "$URL/$IMG"
        sha256sum -c <<<"$sum  $W/$IMG" >/dev/null
        mv "$W/$IMG" "/cache/$IMG"
    fi
}
seed() {
    ssh-keygen -q -t ed25519 -N '' -C vmtest -f key
    printf '%s\n' '#cloud-config' 'hostname: vmtest' 'users:' '  - name: root' "    ssh_authorized_keys: [\"$(cat key.pub)\"]" 'disable_root: false' 'ssh_pwauth: false' > seed/user-data
    echo 'instance-id: vmtest' > seed/meta-data
    : > seed/vendor-data
    : > seed/network-config
    (cd seed && exec python3 -m http.server 8000 --bind 127.0.0.1) >/dev/null 2>&1 &
}
wait_ssh() {
    local i
    for i in $(seq 90); do
        if vm true 2>/dev/null; then return 0; fi
        sleep 2
    done
    echo "虛擬機的 SSH 沒有起來" >&2
    tail -40 console.log >&2
    return 1
}
boot() {
    qemu-img create -q -f qcow2 -F qcow2 -b "/cache/$IMG" disk.qcow2 16G
    qemu-system-x86_64 -enable-kvm -cpu host -m 4096 -smp 2 -drive file=disk.qcow2,if=virtio \
        -smbios 'type=1,serial=ds=nocloud;s=http://10.0.2.2:8000/' \
        -netdev user,id=n0,hostfwd=tcp:127.0.0.1:2222-:22 -device virtio-net-pci,netdev=n0 \
        -display none -serial file:console.log -daemonize -pidfile vm.pid
    wait_ssh
    vm 'timeout 300 cloud-init status --wait >/dev/null || [ $? = 2 ]'
}
reboot_vm() {
    local old new i
    old="$(vm cat /proc/sys/kernel/random/boot_id)"
    vm systemctl reboot 2>/dev/null || true
    for i in $(seq 90); do
        sleep 2
        new="$(vm cat /proc/sys/kernel/random/boot_id 2>/dev/null)" || continue
        [ "$new" = "$old" ] || return 0
    done
    echo "重開機後 SSH 沒有起來" >&2
    tail -40 console.log >&2
    return 1
}
failed=0
phase() {
    local c
    for c in "$@"; do
        say "$c:$stage"
        if ! vm "timeout -k 10 300 bash /root/repo/test/vm/case.sh $c $stage"; then failed=1; echo "FAIL - $c:$stage"; fi
    done
}
say "準備 $IMG"
fetch
seed
say 開機
boot
rsync -a --exclude .git -e "ssh -i key -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR" /repo/ root@127.0.0.1:/root/repo/
stage=before phase "$@"
say 重開機
reboot_vm
stage=after phase "$@"
state="$(vm 'timeout 120 systemctl is-system-running --wait' || true)"
echo "系統狀態:$state"
if [ "$state" != running ]; then vm 'systemctl --failed --no-pager' || true; failed=1; fi
say 結束
exit "$failed"
