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
    ! grep -Eq '^(pool|server|peer)[[:space:]]' /etc/chrony/chrony.conf || false
    ! grep -q '^sourcedir /run/chrony-dhcp' /etc/chrony/chrony.conf || false
    grep -q '^sourcedir /etc/chrony/sources.d' /etc/chrony/chrony.conf
    [ -z "$(find /etc/chrony -name '*.bak-*' -print -quit)" ]
    calls | grep -q 'systemctl restart chrony'
}

@test "time-sync:chrony 重跑時不再備份" {
    chrony_box
    s here --server 192.0.2.10
    rm -rf "$STATE"
    run s here --server 192.0.2.10
    [ "$status" -eq 0 ]
    [ ! -e "$STATE" ]
    run s restore
    [ "$status" -ne 0 ]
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
    [ ! -e "$STATE" ]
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
    [ -z "$(find /etc/chrony -name '*.bak-*' -print -quit)" ]
}

@test "time-sync:restore 沒有備份時失敗並說明原因" {
    run s restore
    [ "$status" -ne 0 ]
    [[ "$output" =~ (沒有|找不到|尚無|無可用|未找到).*(備份|記錄|紀錄)|(備份|記錄|紀錄).*不存在 ]]
}

@test "time-sync:here 建立 restore 備份，重跑後仍還原最初的 chrony 設定與來源" {
    chrony_box
    cp -a /etc/chrony "$T/before"
    s here --server 192.0.2.10
    [ "$(stat -c %a "$STATE")" = 700 ]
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
    [ ! -e /etc/systemd/timesyncd.conf.d ]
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
    chmod 640 /etc/chrony/chrony.conf
    mv /etc/chrony/chrony.conf "$T/real-chrony.conf"
    cp "$T/real-chrony.conf" "$T/before"
    ln -s "$T/real-chrony.conf" /etc/chrony/chrony.conf
    s here --server 192.0.2.10
    run s restore
    [ "$status" -eq 0 ]
    [ -L /etc/chrony/chrony.conf ]
    [ "$(readlink /etc/chrony/chrony.conf)" = "$T/real-chrony.conf" ]
    cmp "$T/before" /etc/chrony/chrony.conf
    [ "$(stat -Lc %a /etc/chrony/chrony.conf)" = 640 ]
    [ ! -e "$STATE" ]
}

@test "time-sync:第二輪 restore 還原管理者改過的 chrony 設定" {
    chrony_box
    s here --server 192.0.2.10
    s restore
    echo 'server admin.example.org iburst' >> /etc/chrony/chrony.conf
    cp /etc/chrony/chrony.conf "$T/admin"
    s here --server 192.0.2.10
    ! grep -q '^server admin' /etc/chrony/chrony.conf || false
    s restore
    cmp "$T/admin" /etc/chrony/chrony.conf
    [ ! -e "$STATE" ]
}

@test "time-sync:第二次 here 新移除的來源和第一次移除的來源都能還原" {
    chrony_box
    dir=/etc/chrony/sources.d
    cp "$dir/lab.sources" "$T/lab"
    s here --server 192.0.2.10
    [ ! -e "$dir/lab.sources" ]
    echo 'server 192.0.2.88 iburst' > "$dir/extra.sources"
    cp "$dir/extra.sources" "$T/extra"
    s here --server 192.0.2.10
    [ ! -e "$dir/extra.sources" ]
    s restore
    cmp "$T/lab" "$dir/lab.sources"
    cmp "$T/extra" "$dir/extra.sources"
    [ ! -e "$dir/nas.sources" ]
    [ ! -e "$STATE" ]
}

@test "time-sync:先後套用兩種服務，分別還原啟動與停用狀態" {
    chrony_box
    stub systemctl 'case "$1 ${@: -1}" in
        "is-active systemd-timesyncd") exit 3 ;;
        "is-enabled systemd-timesyncd") [ -e "$T/ntp-enabled" ] || { echo disabled; exit 1; } ;;
    esac'
    stub timedatectl 'case "$*" in "set-ntp true") touch "$T/ntp-enabled" ;; esac'
    s here --server 192.0.2.10 --impl chrony
    s here --server 192.0.2.10 --impl timesyncd
    [ -e "$T/ntp-enabled" ]
    : > "$T/log/calls"
    s restore
    calls | grep -q '^systemctl restart chrony'
    calls | grep -q '^systemctl disable .*systemd-timesyncd'
    calls | grep -Eq '^systemctl (stop|disable --now) .*systemd-timesyncd'
    [ -f /etc/chrony/sources.d/lab.sources ]
    [ ! -e /etc/systemd/timesyncd.conf.d ]
    [ ! -e "$STATE" ]
}

@test "time-sync:重啟失敗後保留記錄，重試成功才清除" {
    chrony_box
    cp /etc/chrony/chrony.conf "$T/before"
    s here --server 192.0.2.10
    stub systemctl 'if [ "$1" = restart ]; then exit 1; fi'
    run s restore
    [ "$status" -ne 0 ]
    [ -d "$STATE" ]
    stub systemctl
    : > "$T/log/calls"
    s restore
    calls | grep -q '^systemctl restart chrony'
    cmp "$T/before" /etc/chrony/chrony.conf
    [ ! -e "$STATE" ]
}

@test "time-sync:替換 timesyncd 設定不留額外備份，已符合目標時不建立記錄" {
    dir=/etc/systemd/timesyncd.conf.d
    mkdir -p "$dir"
    echo '[Time]' > "$dir/zz-nas.conf"
    s here --server 192.0.2.10 --impl timesyncd
    [ -z "$(find "$dir" -name '*.bak-*' -print -quit)" ]
    rm -rf "$STATE"
    s here --server 192.0.2.10 --impl timesyncd
    [ ! -e "$STATE" ]
    run s restore
    [ "$status" -ne 0 ]
}

@test "time-sync:timesyncd 已移除時 restore 警告並跳過服務，清除記錄" {
    stub systemctl 'case "$1" in is-active) exit 3 ;; is-enabled) echo disabled; exit 1 ;; esac'
    s here --server 192.0.2.10 --impl timesyncd
    stub systemctl 'case "$1" in
        show) echo not-found ;;
        enable|disable|stop|restart) exit 5 ;;
    esac'
    : > "$T/log/calls"
    run s restore
    [ "$status" -eq 0 ]
    [[ "$output" == *警告*systemd-timesyncd* ]]
    [ "$(calls)" = "systemctl show -p LoadState --value systemd-timesyncd" ]
    [ ! -e /etc/systemd/timesyncd.conf.d/zz-nas.conf ]
    [ ! -e "$STATE" ]
}

@test "time-sync:查詢服務失敗時 restore 保留記錄" {
    chrony_box
    s here --server 192.0.2.10
    stub systemctl 'if [ "$1" = show ]; then exit 1; fi'
    run s restore
    [ "$status" -ne 0 ]
    [ -f "$STATE/values/chrony-service" ]
}

@test "time-sync:套用時查不到服務狀態就停止，不記成停止或停用" {
    for q in is-active is-enabled; do
        rm -rf "$STATE" /etc/systemd/timesyncd.conf.d
        stub systemctl "case \"\$1\" in $q) exit 1 ;; esac"
        : > "$T/log/calls"
        run s here --server 192.0.2.10 --impl timesyncd
        [ "$status" -ne 0 ]
        [ ! -e "$STATE/values/timesyncd-service" ]
        [ ! -e /etc/systemd/timesyncd.conf.d/zz-nas.conf ]
        ! calls | grep -q '^systemctl restart' || false
    done
}

@test "time-sync:chrony 查不到服務狀態時不改任何設定" {
    chrony_box
    cp /etc/chrony/chrony.conf "$T/before"
    for rc in 1 4; do
        stub systemctl "case \"\$1\" in is-active) exit $rc ;; esac"
        : > "$T/log/calls"
        run s here --server 192.0.2.10
        [ "$status" -ne 0 ]
        [ ! -e "$STATE" ]
        cmp "$T/before" /etc/chrony/chrony.conf
        [ ! -e /etc/chrony/sources.d/nas.sources ]
        [ -f /etc/chrony/sources.d/lab.sources ]
        ! calls | grep -q '^systemctl restart' || false
    done
}

@test "time-sync:LoadState 查詢失敗或 is-enabled 結束碼不是 0、1 時停止" {
    chrony_box
    cp /etc/chrony/chrony.conf "$T/before"
    stub systemctl 'case "$1" in show) exit 4 ;; esac'
    run s here --server 192.0.2.10
    [ "$status" -ne 0 ]
    [ ! -e "$STATE" ]
    cmp "$T/before" /etc/chrony/chrony.conf
    stub systemctl 'case "$1" in is-enabled) echo not-found; exit 4 ;; esac'
    run s here --server 192.0.2.10 --impl timesyncd
    [ "$status" -ne 0 ]
    [ ! -e "$STATE/values/timesyncd-service" ]
    [ ! -e /etc/systemd/timesyncd.conf.d/zz-nas.conf ]
}
