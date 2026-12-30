#!/usr/bin/env bats

load helper

setup() {
    common_setup
    dir=/etc/apt/apt.conf.d
    f="$dir/99zz-lab-auto-upgrades"
    state=/var/lib/onboard/apt-hold
    orig="$state/99zz-lab-auto-upgrades.orig"
    absent="$state/99zz-lab-auto-upgrades.absent"
    mkdir -p "$dir"
    rm -rf "$state"
    find "$dir" -mindepth 1 -delete
    cat > "$T/expected" <<'CONF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Package-Blacklist {
    "nvidia-";
    "libnvidia-";
    "xserver-xorg-video-nvidia";
    "cuda";
    "linux-";
    "docker";
    "containerd";
};
CONF
    setup_done
}
teardown() { setup_ok || return 0; rm -rf "$state"; find "$dir" -mindepth 1 -delete; common_teardown; }
s() { bash /repo/onboard/apt-hold.sh "$@"; }

@test "apt-hold:新建設定檔並留下空白標記" {
    s here
    cmp "$T/expected" "$f"
    [ -f "$absent" ]
    [ ! -s "$absent" ]
    [ ! -e "$orig" ]
}

@test "apt-hold:新建設定檔權限 644,一般使用者 check 通過" {
    s here
    [ "$(stat -c %a "$f")" = 644 ]
    run setpriv --reuid=65534 --regid=65534 --clear-groups bash /repo/onboard/apt-hold.sh check
    [ "$status" -eq 0 ]
}

@test "apt-hold:重跑時不改檔也不備份" {
    s here
    touch -d @1000000000 "$f"
    s here
    [ "$(stat -c %Y "$f")" = 1000000000 ]
    [ ! -e "$orig" ]
    [ -f "$absent" ]
}

@test "apt-hold:check 確認內容,多一個換行就失敗" {
    s here
    run s check
    [ "$status" -eq 0 ]
    [ -n "$output" ]
    printf '\n' >> "$f"
    run s check
    [ "$status" -eq 1 ]
    [ -n "$output" ]
}

@test "apt-hold:check 找不到設定檔時失敗" {
    run s check
    [ "$status" -eq 1 ]
    [ -n "$output" ]
}

@test "apt-hold:remove 刪除新建的設定檔與標記,可重跑" {
    s here
    s remove
    [ ! -e "$f" ]
    [ ! -e "$absent" ]
    s remove
}

@test "apt-hold:只備份一次,remove 完整還原原檔" {
    printf 'APT::Periodic::Unattended-Upgrade "0";' > "$T/before"
    cp "$T/before" "$f"
    s here
    cmp "$T/expected" "$f"
    cmp "$T/before" "$orig"
    [ ! -e "$absent" ]
    printf '\n' >> "$f"
    s here
    s remove
    cmp "$T/before" "$f"
    [ ! -e "$orig" ]
}

@test "apt-hold:原檔內容相同時不留紀錄,remove 保留原檔" {
    cp "$T/expected" "$f"
    s here
    [ ! -e "$orig" ]
    [ ! -e "$absent" ]
    s remove
    cmp "$T/expected" "$f"
}

@test "apt-hold:原檔不同時 apt.conf.d 只留設定檔" {
    printf 'APT::Periodic::Unattended-Upgrade "0";' > "$f"
    s here
    [ "$(ls -A "$dir")" = 99zz-lab-auto-upgrades ]
}

@test "apt-hold:備份中斷時不留下殘缺備份" {
    printf 'APT::Periodic::Unattended-Upgrade "0";' > "$T/before"
    cp "$T/before" "$f"
    mkdir -p "$T/failcp"
    printf '#!/bin/sh\nfor a; do d=$a; done\nprintf x > "$d"\nexit 1\n' > "$T/failcp/cp"
    chmod +x "$T/failcp/cp"
    run env PATH="$T/failcp:$PATH" bash /repo/onboard/apt-hold.sh here
    [ "$status" -ne 0 ]
    [ ! -e "$orig" ]
    cmp "$T/before" "$f"
    s here
    cmp "$T/before" "$orig"
}
