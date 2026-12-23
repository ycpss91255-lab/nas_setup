#!/usr/bin/env bats

load helper

setup() {
    common_setup
    rm -rf /etc/chrony /etc/systemd/timesyncd.conf.d /etc/systemd/timesyncd.conf
    stub systemctl
    stub timedatectl
}
teardown() { rm -rf /etc/chrony /etc/systemd/timesyncd.conf.d /etc/systemd/timesyncd.conf; common_teardown; }
s() { bash /repo/onboard/time-sync.sh "$@"; }
chrony_box() {
    mkdir -p /etc/chrony/sources.d
    printf 'sourcedir /etc/chrony/sources.d\nsourcedir /run/chrony-dhcp\npool ntp.example.org iburst\nmakestep 1 3\n' > /etc/chrony/chrony.conf
    printf 'server 192.0.2.99 iburst\n' > /etc/chrony/sources.d/lab.sources
    stub chronyc 'echo "^* 192.0.2.10 3 6 377 1 +1us[+1us] +/- 1ms"'
}

@test "time-sync:chrony 只留 NAS 一個來源" {
    chrony_box
    run s here --server 192.0.2.10
    [ "$status" -eq 0 ]
    [ "$(cat /etc/chrony/sources.d/nas.sources)" = "server 192.0.2.10 iburst" ]
    [ ! -e /etc/chrony/sources.d/lab.sources ]
    ls /etc/chrony/sources.d/lab.sources.bak-* >/dev/null
    ! grep -Eq '^(pool|server|peer)[[:space:]]' /etc/chrony/chrony.conf
    ! grep -q '^sourcedir /run/chrony-dhcp' /etc/chrony/chrony.conf
    grep -q '^sourcedir /etc/chrony/sources.d' /etc/chrony/chrony.conf
    ls /etc/chrony/chrony.conf.bak-* >/dev/null
    calls | grep -q 'systemctl restart chrony'
}

@test "time-sync:chrony 重跑時不再備份" {
    chrony_box
    s here --server 192.0.2.10
    rm -f /etc/chrony/*.bak-* /etc/chrony/sources.d/*.bak-*
    run s here --server 192.0.2.10
    [ "$status" -eq 0 ]
    ! ls /etc/chrony/*.bak-* /etc/chrony/sources.d/*.bak-* 2>/dev/null
}

@test "time-sync:chrony.conf 沒有讀 sources.d 時停止" {
    chrony_box
    printf 'pool ntp.example.org iburst\n' > /etc/chrony/chrony.conf
    run s here --server 192.0.2.10
    [ "$status" -ne 0 ]
    [[ "$output" == *"sources.d"* ]]
    [ -e /etc/chrony/sources.d/lab.sources ]
}

@test "time-sync:timesyncd 用排在最後的 drop-in,NTP 與 FallbackNTP 都指向 NAS" {
    mkdir -p /etc/systemd/timesyncd.conf.d
    printf '[Time]\nNTP=\n' > /etc/systemd/timesyncd.conf
    printf '[Time]\nFallbackNTP=ntp.example.org\n' > /etc/systemd/timesyncd.conf.d/vendor.conf
    run s here --server 192.0.2.10 --impl timesyncd
    [ "$status" -eq 0 ]
    f=/etc/systemd/timesyncd.conf.d/zz-nas.conf
    grep -qx 'NTP=192.0.2.10' "$f"
    grep -qx 'FallbackNTP=192.0.2.10' "$f"
    [ "$(ls /etc/systemd/timesyncd.conf.d/*.conf | sort | tail -1)" = "$f" ]
    calls | grep -q 'systemctl restart systemd-timesyncd'
}

@test "time-sync:--dry-run 不改檔案" {
    chrony_box
    run s here --server 192.0.2.10 --dry-run
    [ "$status" -eq 0 ]
    [ -e /etc/chrony/sources.d/lab.sources ]
    [ ! -e /etc/chrony/sources.d/nas.sources ]
}

@test "time-sync:check 確認同步來源是 NAS" {
    chrony_box
    s here --server 192.0.2.10
    run s check --server 192.0.2.10
    [ "$status" -eq 0 ]
    run s check --server 192.0.2.11
    [ "$status" -ne 0 ]
}

@test "time-sync:check 有其他來源時失敗" {
    chrony_box
    stub chronyc 'printf "^* 192.0.2.10 3 6 377 1 +1us[+1us] +/- 1ms\n^- 192.0.2.99 3 6 377 1 +1us[+1us] +/- 1ms\n"'
    s here --server 192.0.2.10
    run s check --server 192.0.2.10
    [ "$status" -ne 0 ]
}

@test "time-sync:伺服器名稱不合規則時拒絕" {
    chrony_box
    run s here --server 'x;rm'
    [ "$status" -ne 0 ]
}
