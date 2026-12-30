#!/usr/bin/env bats

load helper

setup() {
    common_setup
    cp -a /etc/hosts "$T/hosts.orig"
    rm -rf /etc/cloud
    printf 'old-name\n' > "$T/hn"
    stub hostnamectl 'case "$1" in set-hostname) printf "%s\n" "$2" > '"$T"'/hn ;; *) cat '"$T"'/hn ;; esac'
    printf '127.0.0.1 localhost\n127.0.1.1 old-name\n::1 localhost\n' > /etc/hosts
    setup_done
}
teardown() { setup_ok || return 0; restore "$T/hosts.orig" /etc/hosts; rm -f /etc/hosts.bak-*; rm -rf /etc/cloud; common_teardown; }
s() { bash /repo/onboard/hostname.sh "$@"; }

@test "hostname:設定名稱並改掉 127.0.1.1 那行" {
    run s here --name node-01
    [ "$status" -eq 0 ]
    [ "$(cat "$T/hn")" = node-01 ]
    grep -qx '127.0.1.1 node-01' /etc/hosts
    ! grep -q old-name /etc/hosts || false
    ls /etc/hosts.bak-* >/dev/null
}

@test "hostname:沒有 127.0.1.1 那行時補上" {
    printf '127.0.0.1 localhost\n' > /etc/hosts
    run s here --name node-01
    [ "$status" -eq 0 ]
    grep -qx '127.0.1.1 node-01' /etc/hosts
}

@test "hostname:已經設定好時不改、不留備份" {
    s here --name node-01
    rm -f /etc/hosts.bak-*
    run s here --name node-01
    [ "$status" -eq 0 ]
    [[ "$output" == *"不用改"* ]]
    ! ls /etc/hosts.bak-* 2>/dev/null
}

@test "hostname:名稱不合規則時拒絕" {
    run s here --name 'bad_name!'
    [ "$status" -ne 0 ]
    [ "$(cat "$T/hn")" = old-name ]
}

@test "hostname:--dry-run 不改任何東西" {
    run s here --name node-01 --dry-run
    [ "$status" -eq 0 ]
    [ "$(cat "$T/hn")" = old-name ]
    grep -qx '127.0.1.1 old-name' /etc/hosts
}

@test "hostname:有 cloud-init 時寫入保留名稱的設定" {
    mkdir -p /etc/cloud/cloud.cfg.d; : > /etc/cloud/cloud.cfg
    run s here --name node-01
    [ "$status" -eq 0 ]
    grep -q 'preserve_hostname: true' /etc/cloud/cloud.cfg.d/99-onboard-hostname.cfg
    grep -q 'manage_etc_hosts: false' /etc/cloud/cloud.cfg.d/99-onboard-hostname.cfg
}

@test "hostname:check 名稱不符時失敗" {
    run s check --name node-01
    [ "$status" -ne 0 ]
    s here --name node-01
    run s check --name node-01
    [ "$status" -eq 0 ]
}
