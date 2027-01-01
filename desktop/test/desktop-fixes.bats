#!/usr/bin/env bats

export DROPIN=etc/systemd/user/xdg-document-portal.service.d/10-killmode.conf
export NOTIFIER=etc/systemd/user/snap.firmware-updater.firmware-notifier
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
echo "$*" >> "$S/systemctl.log"
u=/etc/systemd/user/spice-vdagent.service
case "$*" in
    'reload user@*.service')
        for f in "$DROPIN" "$NOTIFIER".{service,timer}.d/10-skip-greeter.conf; do
            [ -f "/${f%.d/*}" ] || continue
            cmp -s "/repo/desktop/files/$f" "/$f" || exit 1
        done
        touch "$S/dropin-ready"
        exit "${RELOAD_STATUS:-0}" ;;
    --version) echo "systemd 255 (255)" ;;
    "--global mask"*) ln -sf /dev/null "$u" ;;
    "--global unmask"*) rm -f "$u" ;;
esac
F
}

teardown() {
    rm -rf "$S" "/$(dirname "$DROPIN")" "$MASK" /etc/systemd/user/xdg-document-portal.service /usr/lib/systemd/user/spice-vdagent.service /etc/X11/default-display-manager /var/lib/nas-desktop-fixes
    rm -rf "/$NOTIFIER".{service,timer}{,.d}
    rm -f /etc/apparmor.d/{,local/}fusermount3
    rm -f /usr/share/dbus-1/system.d/org.freedesktop.MalcontentTest.conf
    rm -f /etc/sysusers.d/malcontent-{timerd,timer-extension-agent,webd}.conf
}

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

@test "安裝:寫入 drop-in 後重新載入執行中的 user manager" {
    desktop_machine
    touch /etc/systemd/user/xdg-document-portal.service "/$NOTIFIER".{service,timer}
    bash /repo/desktop/install-desktop-fixes.sh here
    grep -Fx 'reload user@*.service' "$S/systemctl.log"
    [ -f "$S/dropin-ready" ]
}

@test "安裝:只套用 notifier 時寫完兩個 drop-in 才重新載入一次" {
    desktop_machine
    rm /usr/lib/systemd/user/spice-vdagent.service
    touch "/$NOTIFIER".{service,timer}
    run bash /repo/desktop/install-desktop-fixes.sh here
    echo "$output"
    [ "$status" -eq 0 ]
    [ -f "$S/dropin-ready" ]
    [ "$(grep -Fxc 'reload user@*.service' "$S/systemctl.log")" -eq 1 ]
    [[ "$output" == *"重新載入執行中的 user manager"*"套用 1 項"* ]]
}

@test "安裝:systemd-sysusers 失敗時已重新載入 user manager 一次" {
    desktop_machine
    touch "/$NOTIFIER".{service,timer}
    mkdir -p /usr/share/dbus-1/system.d
    touch /usr/share/dbus-1/system.d/org.freedesktop.MalcontentTest.conf
    fake systemd-sysusers <<< 'exit 42'
    run bash /repo/desktop/install-desktop-fixes.sh here
    echo "$output"
    [ "$status" -eq 42 ]
    [ -f "$S/dropin-ready" ]
    [ "$(grep -Fxc 'reload user@*.service' "$S/systemctl.log")" -eq 1 ]
}

@test "安裝:只套用 spice 時重新載入 user manager" {
    desktop_machine
    bash /repo/desktop/install-desktop-fixes.sh here
    masked
    grep -Fx 'reload user@*.service' "$S/systemctl.log"
}

@test "安裝:只套用 AppArmor 時不重新載入 user manager" {
    desktop_machine
    rm /usr/lib/systemd/user/spice-vdagent.service
    mkdir -p /etc/apparmor.d
    echo 'include if exists <local/fusermount3>' > /etc/apparmor.d/fusermount3
    fake apparmor_parser <<< 'exit 0'
    > "$S/systemctl.log"
    bash /repo/desktop/install-desktop-fixes.sh here
    [ -f /etc/apparmor.d/local/fusermount3 ]
    run grep '^reload ' "$S/systemctl.log"
    [ "$status" -eq 1 ]
}

@test "安裝:再次執行時沒有要套用的項目就不重新載入" {
    desktop_machine
    touch /etc/systemd/user/xdg-document-portal.service
    bash /repo/desktop/install-desktop-fixes.sh here
    > "$S/systemctl.log"
    bash /repo/desktop/install-desktop-fixes.sh here
    run grep -Fx 'reload user@*.service' "$S/systemctl.log"
    [ "$status" -eq 1 ]
}

@test "安裝:重新載入 user manager 失敗只顯示警告" {
    desktop_machine
    export RELOAD_STATUS=1
    touch "/$NOTIFIER".{service,timer}
    run bash /repo/desktop/install-desktop-fixes.sh here
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"警告:重新載入 user manager 失敗，請手動執行 sudo systemctl reload 'user@*.service'"* ]]
}
