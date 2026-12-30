#!/usr/bin/env bats

DROPIN=etc/systemd/user/xdg-document-portal.service.d/10-killmode.conf
MASK=/etc/systemd/user/spice-vdagent.service

setup() {
    S="$(mktemp -d)"; export S
    export PATH="$S/bin:$PATH"
    mkdir -p "$S/bin" /etc/systemd/user
    fake ssh <<'F'
while [ $# -gt 0 ]; do
    case "$1" in
        -G|-O) exit 0 ;;
        -o) shift 2 ;;
        -fN) exit 0 ;;
        -*) shift ;;
        *) break ;;
    esac
done
shift
exec bash -c "$*"
F
    fake systemctl <<'F'
u=/etc/systemd/user/spice-vdagent.service
case "$*" in
    --version) echo "systemd 255 (255)" ;;
    "--global mask"*) ln -sf /dev/null "$u" ;;
    "--global unmask"*) rm -f "$u" ;;
esac
F
}

teardown() { rm -rf "$S" "/$(dirname "$DROPIN")" "$MASK" /usr/lib/systemd/user/spice-vdagent.service /etc/X11/default-display-manager /var/lib/nas-desktop-fixes; }

fake() { { echo '#!/bin/bash'; cat; } > "$S/bin/$1"; chmod +x "$S/bin/$1"; }

desktop_machine() {
    fake dpkg-query <<'F'
[ "${@: -1}" = gdm3 ] && echo "install ok installed 46.0"
F
    fake systemd-detect-virt <<'F'
echo none
F
    mkdir -p /etc/X11 /usr/lib/systemd/user
    echo /usr/sbin/gdm3 > /etc/X11/default-display-manager
    printf '[Service]\nExecStart=/bin/true\n' > /usr/lib/systemd/user/spice-vdagent.service
}

masked() { [ "$(readlink "$MASK")" = /dev/null ]; }

@test "遠端移除:機器已經不是 gdm3 桌面也要移除之前的設定" {
    install -D -m 644 "/repo/desktop/files/$DROPIN" "/$DROPIN"
    run bash /repo/desktop/remove-desktop-fixes.sh --host node1 --yes
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "/$DROPIN" ]
}

@test "遠端安裝:不是 gdm3 桌面仍然跳過" {
    run bash /repo/desktop/install-desktop-fixes.sh --host node1 --yes
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *不是適用的桌面機* ]]
}

@test "spice:安裝時 mask 的,移除時還原" {
    desktop_machine
    run bash /repo/desktop/install-desktop-fixes.sh here
    echo "$output"
    [ "$status" -eq 0 ]
    masked
    run bash /repo/desktop/remove-desktop-fixes.sh here
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -L "$MASK" ]
    [ ! -e /var/lib/nas-desktop-fixes ]
}

@test "spice:安裝前就已經 mask 的,移除時保留並說明" {
    desktop_machine
    ln -s /dev/null "$MASK"
    bash /repo/desktop/install-desktop-fixes.sh here
    run bash /repo/desktop/remove-desktop-fixes.sh here
    echo "$output"
    [ "$status" -eq 0 ]
    masked
    [[ "$output" == *"unmask $(basename "$MASK")"* ]]
}

@test "check:multi-user.target 時桌面修正不適用" {
    fake systemctl <<'F'
[ "$1" = get-default ] && echo multi-user.target
F
    run bash /repo/desktop/install-desktop-fixes.sh check
    [ "$status" -eq 0 ]
    [[ "$output" == *"server 模式(multi-user.target),桌面修正不適用"* ]]
    [[ "$output" != *"待套用"* ]]
}
