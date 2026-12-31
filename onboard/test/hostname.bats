#!/usr/bin/env bats

load helper

STATE=/var/lib/onboard/restore/hostname

setup() {
    common_setup
    rm -rf "$STATE"
    cp -a /etc/hosts "$T/hosts.orig"
    rm -rf /etc/cloud
    printf 'old-name\n' > "$T/hn"
    printf 'old-transient\n' > "$T/tn"
    printf 'Old Pretty\n' > "$T/pretty"
    stub hostnamectl 'case "$1" in
        set-hostname)
            if [ "$2" = --pretty ]; then
                printf "%s\n" "$3" > "'"$T"'/pretty"
            else
                printf "%s\n" "$2" > "'"$T"'/hn"
                printf "%s\n" "$2" > "'"$T"'/tn"
                : > "'"$T"'/pretty"
            fi ;;
        --static) cat "'"$T"'/hn" ;;
        --pretty) cat "'"$T"'/pretty" ;;
        --transient|*) cat "'"$T"'/tn" ;;
    esac'
    printf '127.0.0.1 localhost\n127.0.1.1 old-name\n::1 localhost\n' > /etc/hosts
    setup_done
}
teardown() {
    setup_ok || return 0
    rm -rf "$STATE"
    restore "$T/hosts.orig" /etc/hosts
    if [ -f "$T/hostname.orig" ]; then restore "$T/hostname.orig" /etc/hostname; fi
    rm -f /etc/hosts.bak-*
    rm -rf /etc/cloud
    common_teardown
}
s() { bash /repo/onboard/hostname.sh "$@"; }

@test "hostname:設定名稱並改掉 127.0.1.1 那行" {
    run s here --name node-01
    [ "$status" -eq 0 ]
    [ "$(cat "$T/hn")" = node-01 ]
    grep -qx '127.0.1.1 node-01' /etc/hosts
    ! grep -q old-name /etc/hosts || false
    ! compgen -G '/etc/hosts.bak-*' || false
}

@test "hostname:沒有 127.0.1.1 那行時補上" {
    printf '127.0.0.1 localhost\n' > /etc/hosts
    run s here --name node-01
    [ "$status" -eq 0 ]
    grep -qx '127.0.1.1 node-01' /etc/hosts
}

@test "hostname:已經設定好時不改、不留備份" {
    echo node-01 > "$T/hn"
    printf '127.0.0.1 localhost\n127.0.1.1 node-01\n' > /etc/hosts
    run s here --name node-01
    [ "$status" -eq 0 ]
    [[ "$output" == *"不用改"* ]]
    [ ! -e "$STATE" ]
    run s restore
    [ "$status" -ne 0 ]
}

@test "hostname:名稱不合規則時拒絕" {
    run s here --name 'bad_name!'
    [ "$status" -ne 0 ]
    [ "$(cat "$T/hn")" = old-name ]
}

@test "hostname:--dry-run 不改任何東西" {
    run s here --name node-01 --dry-run
    [ "$status" -eq 0 ]
    [ ! -e "$STATE" ]
    [ "$(cat "$T/hn")" = old-name ]
    grep -qx '127.0.1.1 old-name' /etc/hosts
}

@test "hostname:有 cloud-init 時寫入保留名稱的設定" {
    mkdir -p /etc/cloud/cloud.cfg.d; : > /etc/cloud/cloud.cfg
    run s here --name node-01
    [ "$status" -eq 0 ]
    grep -q 'preserve_hostname: true' /etc/cloud/cloud.cfg.d/99-onboard-hostname.cfg
    grep -q 'manage_etc_hosts: false' /etc/cloud/cloud.cfg.d/99-onboard-hostname.cfg
    [ -z "$(find /etc/cloud -name '*.bak-*' -print -quit)" ]
}

@test "hostname:check 名稱不符時失敗" {
    run s check --name node-01
    [ "$status" -ne 0 ]
    s here --name node-01
    run s check --name node-01
    [ "$status" -eq 0 ]
}

@test "hostname:restore 沒有備份時失敗並說明原因" {
    run s restore
    [ "$status" -ne 0 ]
    [[ "$output" =~ (沒有|找不到|尚無|無可用|未找到).*(備份|記錄|紀錄)|(備份|記錄|紀錄).*不存在 ]]
}

@test "hostname:here 建立 restore 備份，重跑後仍還原最初的名稱和檔案" {
    cp /etc/hosts "$T/before"
    mkdir -p /etc/cloud/cloud.cfg.d
    : > /etc/cloud/cloud.cfg
    s here --name node-01
    [ "$(stat -c %a "$STATE")" = 700 ]
    [ -n "$(find "$STATE" -type f -print -quit)" ]
    s here --name node-02
    run s restore
    [ "$status" -eq 0 ]
    [ "$(cat "$T/hn")" = old-name ]
    cmp "$T/before" /etc/hosts
    [ ! -e /etc/cloud/cloud.cfg.d/99-onboard-hostname.cfg ]
}

@test "hostname:restore 還原原本的 pretty 主機名稱" {
    printf 'Old Pretty\n' > "$T/pretty"
    s here --name node-01
    run s restore
    [ "$status" -eq 0 ]
    [ "$(cat "$T/hn")" = old-name ]
    [ "$(cat "$T/pretty")" = 'Old Pretty' ]
}

@test "hostname:restore 不接受 --dry-run,不修改" {
    s here --name node-01
    cp /etc/hosts "$T/after"
    run s restore --dry-run
    [ "$status" -ne 0 ]
    [ "$(cat "$T/hn")" = node-01 ]
    cmp "$T/after" /etc/hosts
}

@test "hostname:cloud-init 設定是符號連結時 restore 還原原本內容" {
    mkdir -p /etc/cloud/cloud.cfg.d
    : > /etc/cloud/cloud.cfg
    printf 'preserve_hostname: false\n' > "$T/real-cloud"
    dropin=/etc/cloud/cloud.cfg.d/99-onboard-hostname.cfg
    chmod 640 "$T/real-cloud"
    cp "$T/real-cloud" "$T/before"
    ln -s "$T/real-cloud" "$dropin"
    s here --name node-01
    run s restore
    [ "$status" -eq 0 ]
    [ "$(readlink "$dropin")" = "$T/real-cloud" ]
    cmp "$T/before" "$dropin"
    [ "$(stat -Lc %a "$dropin")" = 640 ]
    [ ! -e "$STATE" ]
}

@test "hostname:非 root 執行 restore 要求 root" {
    stub id 'echo 1000'
    run s restore
    [ "$status" -ne 0 ]
    [[ "$output" == *root* ]]
}

@test "hostname:第二輪 restore 還原管理者改過的名稱與 hosts" {
    s here --name node-01
    s restore
    echo admin-node > "$T/hn"
    echo 'Admin Node' > "$T/pretty"
    printf '127.0.0.1 localhost\n127.0.1.1 admin-node\n' > /etc/hosts
    cp /etc/hosts "$T/admin"
    s here --name node-02
    [ "$(cat "$T/hn")" = node-02 ]
    grep -qx '127.0.1.1 node-02' /etc/hosts
    s restore
    [ "$(cat "$T/hn")" = admin-node ]
    [ "$(cat "$T/pretty")" = 'Admin Node' ]
    cmp "$T/admin" /etc/hosts
    [ ! -e "$STATE" ]
}

@test "hostname:hostnamectl 還原失敗後保留記錄供重試" {
    cp /etc/hosts "$T/before"
    s here --name node-01
    mv "$T/bin/hostnamectl" "$T/original"
    stub hostnamectl 'if [ "$1" = set-hostname ]; then exit 1; fi
        exec "$T/original" "$@"'
    run s restore
    [ "$status" -ne 0 ]
    [ -d "$STATE" ]
    mv "$T/original" "$T/bin/hostnamectl"
    s restore
    [ "$(cat "$T/hn")" = old-name ]
    [ "$(cat "$T/pretty")" = 'Old Pretty' ]
    cmp "$T/before" /etc/hosts
    [ ! -e "$STATE" ]
}

@test "hostname:沒有 hostnamectl 時記錄並還原 /etc/hostname" {
    [ -f /etc/hostname ] && [ ! -L /etc/hostname ] && [ -w /etc/hostname ] || skip "無法安全修改 /etc/hostname"
    cp /etc/hostname "$T/hostname.orig"
    echo old-name > /etc/hostname
    rm "$T/bin/hostnamectl"
    for cmd in bash dirname id cat grep awk mktemp install mkdir cp mv rmdir rm find; do
        ln -s "$(command -v "$cmd")" "$T/bin/$cmd"
    done
    PATH="$T/bin" s here --name node-01
    [ "$(cat "$STATE/files/etc/hostname")" = old-name ]
    [ "$(cat /etc/hostname)" = node-01 ]
    PATH="$T/bin" s restore
    [ "$(cat /etc/hostname)" = old-name ]
    [ ! -e "$STATE" ]
}
