#!/usr/bin/env bats

load helper

STATE=/var/lib/onboard/restore/time-sync

setup() {
    common_setup
    rm -rf "$STATE"
    rm -rf /etc/chrony /etc/systemd/timesyncd.conf.d /etc/systemd/timesyncd.conf
    stub systemctl
    stub timedatectl
    setup_done
}
teardown() { setup_ok || return 0; rm -rf "$STATE"; rm -rf /etc/chrony /etc/systemd/timesyncd.conf.d /etc/systemd/timesyncd.conf; common_teardown; }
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
    ! grep -Eq '^(pool|server|peer)[[:space:]]' /etc/chrony/chrony.conf || false
    ! grep -q '^sourcedir /run/chrony-dhcp' /etc/chrony/chrony.conf || false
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
    grep -qx 'NTP=' "$f"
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

@test "time-sync:timesyncd 的 drop-in 先清空 NTP、FallbackNTP 再設成 NAS" {
    mkdir -p /etc/systemd/timesyncd.conf.d
    run s here --server 192.0.2.10 --impl timesyncd
    [ "$status" -eq 0 ]
    [ "$(cat /etc/systemd/timesyncd.conf.d/zz-nas.conf)" = "$(printf '[Time]\nNTP=\nNTP=192.0.2.10\nFallbackNTP=\nFallbackNTP=192.0.2.10')" ]
}

@test "time-sync:timesyncd check 用實際生效的來源清單判斷" {
    mkdir -p /etc/systemd/timesyncd.conf.d
    s here --server 192.0.2.10 --impl timesyncd
    stub timedatectl 'case "$1" in show-timesync) printf "SystemNTPServers=192.0.2.10\nFallbackNTPServers=192.0.2.10\nLinkNTPServers=\nServerAddress=192.0.2.10\n" ;; show) echo yes ;; esac'
    run s check --server 192.0.2.10 --impl timesyncd
    echo "$output"
    [ "$status" -eq 0 ]
    stub timedatectl 'case "$1" in show-timesync) printf "SystemNTPServers=192.0.2.10 ntp.example.org\nFallbackNTPServers=192.0.2.10\nLinkNTPServers=\nServerAddress=192.0.2.10\n" ;; show) echo yes ;; esac'
    run s check --server 192.0.2.10 --impl timesyncd
    [ "$status" -ne 0 ]
    stub timedatectl 'case "$1" in show-timesync) printf "SystemNTPServers=192.0.2.10\nFallbackNTPServers=192.0.2.10\nLinkNTPServers=192.0.2.99\nServerAddress=192.0.2.10\n" ;; show) echo yes ;; esac'
    run s check --server 192.0.2.10 --impl timesyncd
    [ "$status" -ne 0 ]
}

@test "time-sync:chrony confdir 裡的來源也停用,sourcedir 寫在 confdir 也接受" {
    chrony_box
    printf 'confdir /etc/chrony/conf.d\n' > /etc/chrony/chrony.conf
    mkdir -p /etc/chrony/conf.d
    printf 'sourcedir /etc/chrony/sources.d\npool ntp.example.org iburst\n' > /etc/chrony/conf.d/10-pool.conf
    run s here --server 192.0.2.10
    echo "$output"
    [ "$status" -eq 0 ]
    ! grep -Eq '^pool[[:space:]]' /etc/chrony/conf.d/10-pool.conf || false
    ls /etc/chrony/conf.d/10-pool.conf.bak-* >/dev/null
}

@test "time-sync:restore 沒有備份時失敗並說明原因" {
    run s restore
    [ "$status" -ne 0 ]
    [[ "$output" =~ (沒有|找不到|尚無|無可用|未找到).*備份|備份.*不存在 ]]
}

@test "time-sync:here 建立 restore 備份，重跑後仍還原最初的 chrony 設定與來源" {
    chrony_box
    cp -a /etc/chrony "$T/before"
    s here --server 192.0.2.10
    [ -n "$(find "$STATE" -type f -print -quit)" ]
    s here --server 192.0.2.11
    : > "$T/log/calls"
    run s restore
    [ "$status" -eq 0 ]
    cmp "$T/before/chrony.conf" /etc/chrony/chrony.conf
    cmp "$T/before/sources.d/lab.sources" /etc/chrony/sources.d/lab.sources
    [ ! -e /etc/chrony/sources.d/nas.sources ]
    calls | grep -q 'systemctl restart chrony'
}

@test "time-sync:restore 移除新增的設定，讓 timesyncd 回到停用且停止的狀態" {
    stub systemctl 'case "$1" in
        is-active) echo inactive; exit 3 ;;
        is-enabled) echo disabled; exit 1 ;;
    esac'
    stub timedatectl 'if [ "$1" = show ]; then echo no; fi'
    s here --server 192.0.2.10 --impl timesyncd
    f=/etc/systemd/timesyncd.conf.d/zz-nas.conf
    [ -f "$f" ]
    : > "$T/log/calls"
    run s restore --dry-run
    [ "$status" -ne 0 ]
    [ -f "$f" ]
    ! calls | grep -Eq 'set-ntp|systemctl (disable|stop)' || false
    run s restore
    [ "$status" -eq 0 ]
    [ ! -e "$f" ]
    calls | grep -Eq 'timedatectl set-ntp false|systemctl disable .*systemd-timesyncd'
    calls | grep -Eq 'timedatectl set-ntp false|systemctl (stop|disable --now) .*systemd-timesyncd'
}

@test "time-sync:非 root 執行 restore 要求 root" {
    stub id 'echo 1000'
    run s restore
    [ "$status" -ne 0 ]
    [[ "$output" == *root* ]]
}

@test "time-sync:只有 chronyd.service 時 restore 操作 chronyd" {
    chrony_box
    stub systemctl 'case "$1" in
        show) [ "${@: -1}" = chrony ] && echo not-found || echo loaded ;;
        is-active) [ "${@: -1}" = chronyd ] || exit 3 ;;
        restart|stop|start) [ "${@: -1}" = chronyd ] || exit 5 ;;
    esac'
    s here --server 192.0.2.10
    : > "$T/log/calls"
    run s restore
    [ "$status" -eq 0 ]
    calls | grep -q '^systemctl restart chronyd'
}

@test "time-sync:chrony.conf 是符號連結時 restore 還原原本內容" {
    chrony_box
    mv /etc/chrony/chrony.conf "$T/real-chrony.conf"
    cp "$T/real-chrony.conf" "$T/before"
    ln -s "$T/real-chrony.conf" /etc/chrony/chrony.conf
    s here --server 192.0.2.10
    run s restore
    [ "$status" -eq 0 ]
    [ -L /etc/chrony/chrony.conf ]
    [ "$(readlink /etc/chrony/chrony.conf)" = "$T/real-chrony.conf" ]
    cmp "$T/before" /etc/chrony/chrony.conf
}
