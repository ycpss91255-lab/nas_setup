#!/usr/bin/env bats

load helper

setup() {
    common_setup
    data=/var/lib/rootless-docker
    config=/etc/rootless-docker
    export root="$data/1000005"
    for path in /home/alice /home/a.b "$data" "$config"; do
        if [ -e "$path" ] || [ -L "$path" ]; then
            echo "$path 已存在"
            return 1
        fi
    done
    for file in subuid subgid; do
        if [ -e "/etc/$file" ] || [ -L "/etc/$file" ]; then
            mv "/etc/$file" "$T/$file"
        fi
    done
    setup_done
    mkdir /home/alice
    chown 1000005 /home/alice
    stub sss_cache
    stub getent 'exit 2'
    stub systemctl '
        case "$*" in
            "stop user@1000005.service")
                [ ! -f "$root/layer" ] || touch "$T/stopped-before-delete"
                [ -z "${STOP_FAIL:-}" ] || exit 1 ;;
            "is-active --quiet sssd") [ -z "${SSSD_DOWN:-}" ] || exit 3 ;;
            "show -p ActiveState --value user@1000005.service")
                echo "${ACTIVE_STATE-inactive}"
                exit "${SHOW_RC:-0}" ;;
            *) exit 1 ;;
        esac
        exit 0
    '
}

teardown() {
    [ -n "${T:-}" ] || return 0
    if setup_ok; then
        rm -rf /home/alice /home/a.b "$data" "$config"
        rm -f /etc/subuid /etc/subgid
    fi
    for file in subuid subgid; do
        if [ -e "$T/$file" ] || [ -L "$T/$file" ]; then
            mv "$T/$file" "/etc/$file"
        fi
    done
    common_teardown
}

clean() { bash /repo/ldap/cleanup-ldap-user.sh clean alice 1000005; }
survey() { bash /repo/ldap/cleanup-ldap-user.sh survey alice; }

make_data() {
    mkdir -p "$root"
    chown 1000005 "$root"
    echo layer > "$root/layer"
    chown 200001 "$root/layer"
}

make_ranges() {
    for file in subuid subgid; do
        printf '%s\n' 10000051:400000:65536 1000006:500000:65536 alice:600000:65536 > "$T/$file.keep"
        cp "$T/$file.keep" "/etc/$file"
        echo 1000005:700000:65536 >> "/etc/$file"
        chown 1234:1235 "/etc/$file"
        chmod 640 "/etc/$file"
    done
    echo 1000005:200000:65536 >> /etc/subuid
    echo 1000005:300000:65536 >> /etc/subgid
}

make_linger() {
    mkdir "$config"
    for file in auto-linger no-linger; do
        printf 'alice2\nalice\nbob\n' > "$config/$file"
    done
}

@test "clean 刪除 alice 的 data-root 和 subuid 擁有的檔案，保留另一個人的資料" {
    make_ranges
    make_data
    mkdir "$data/1000006"
    chown 1000006 "$data/1000006"
    echo keep > "$data/1000006/layer"
    run clean
    [ "$status" -eq 0 ]
    [ ! -e "$root" ]
    [ "$(cat "$data/1000006/layer")" = keep ]
}

@test "clean 只刪 subuid 和 subgid 完整數字 key 的所有行，保留權限與擁有者" {
    make_ranges
    run clean
    [ "$status" -eq 0 ]
    for file in subuid subgid; do
        cmp "$T/$file.keep" "/etc/$file"
        [ "$(stat -c '%u %g %a' "/etc/$file")" = "1234 1235 640" ]
    done
}

@test "clean 從兩份 linger 清單只刪 alice 整行" {
    make_linger
    run clean
    [ "$status" -eq 0 ]
    for file in auto-linger no-linger; do
        printf 'alice2\nbob\n' | cmp - "$config/$file"
    done
}

@test "clean 從兩份 linger 清單刪除 a.b 並保留 axb" {
    mv /home/alice /home/a.b
    mkdir "$config"
    for file in auto-linger no-linger; do
        printf 'axb\na.b\n' > "$config/$file"
    done
    run bash /repo/ldap/cleanup-ldap-user.sh clean a.b 1000005
    [ "$status" -eq 0 ]
    for file in auto-linger no-linger; do
        echo axb | cmp - "$config/$file"
    done
}

make_cleanup_targets() {
    make_ranges
    make_data
    cp /etc/subuid "$T/before"
    cp /etc/subgid "$T/subgid.before"
    echo keep > /home/alice/file
}

assert_data_untouched() {
    [ "$(cat "$root/layer")" = layer ]
    cmp "$T/before" /etc/subuid
    cmp "$T/subgid.before" /etc/subgid
}

assert_targets_untouched() {
    assert_data_untouched
    [ "$(cat "${1:-/home/alice/file}")" = keep ]
    [[ "$(calls)" != *"systemctl stop "* ]]
}

@test "有家目錄但反查 uid 查無結果且 sssd 停止時 survey 拒絕" {
    export SSSD_DOWN=1
    run survey
    [ "$status" -eq 1 ]
    grep -Fx 'getent passwd 1000005' "$T/log/calls"
    grep -Fx 'systemctl is-active --quiet sssd' "$T/log/calls"
}

@test "有家目錄但反查 uid 查無結果且 sssd 停止時 clean 不動任何資料" {
    make_cleanup_targets
    export SSSD_DOWN=1
    run clean
    [ "$status" -ne 0 ]
    grep -Fx 'getent passwd 1000005' "$T/log/calls"
    grep -Fx 'systemctl is-active --quiet sssd' "$T/log/calls"
    assert_targets_untouched
}

@test "clean 重新反查 uid 已屬於 bob 時不動任何資料" {
    make_cleanup_targets
    stub getent '
        [ "$*" = "passwd 1000005" ] || exit 2
        echo "bob:x:1000005:1000005::/home/bob:/bin/bash"
    '
    run clean
    [ "$status" -ne 0 ]
    grep -Fx 'getent passwd 1000005' "$T/log/calls"
    assert_targets_untouched
}

stub_cached_alice() {
    export refreshed_user="$1"
    stub sss_cache '
        [ "$*" = "-u alice" ] || exit 1
        touch "$T/expired"
    '
    stub getent '
        [ "$*" = "passwd 1000005" ] || exit 2
        name=alice
        if [ -f "$T/expired" ]; then
            name="$refreshed_user"
            echo "$name" > "$T/refreshed"
        fi
        echo "$name:x:1000005:1000005::/home/$name:/bin/bash"
    '
}

@test "clean 清除 alice 快取後反查 uid 已屬於 bob 時不動任何資料" {
    make_cleanup_targets
    stub_cached_alice bob
    run clean
    [ "$status" -ne 0 ]
    [ "$(cat "$T/refreshed")" = bob ]
    assert_targets_untouched
}

@test "clean 在節點離線且清除快取後仍查到 alice 時拒絕並提示快取" {
    make_cleanup_targets
    stub_cached_alice alice
    run clean
    [ "$status" -ne 0 ]
    [ "$(cat "$T/refreshed")" = alice ]
    [[ "$output" == *快取* ]]
    assert_targets_untouched
}

@test "clean 拒絕家目錄符號連結並保留目標內容" {
    make_cleanup_targets
    mv /home/alice "$T/target"
    ln -s "$T/target" /home/alice
    chown -h 1000005 /home/alice
    run clean
    [ "$status" -ne 0 ]
    [ "$(readlink /home/alice)" = "$T/target" ]
    assert_targets_untouched "$T/target/file"
}

@test "clean 拒絕家目錄位置的一般檔案" {
    make_cleanup_targets
    mv /home/alice "$T/home"
    mv "$T/home/file" /home/alice
    chown 1000005 /home/alice
    run clean
    [ "$status" -ne 0 ]
    [ -f /home/alice ]
    assert_targets_untouched /home/alice
}

@test "clean 拒絕家目錄位置的斷掉連結" {
    make_cleanup_targets
    mv /home/alice "$T/home"
    ln -s "$T/missing" /home/alice
    chown -h 1000005 /home/alice
    run clean
    [ "$status" -ne 0 ]
    [ "$(readlink /home/alice)" = "$T/missing" ]
    [ ! -e "$T/missing" ]
    assert_targets_untouched "$T/home/file"
}

@test "clean 在家目錄擁有者不符時不停止服務也不動任何資料" {
    make_cleanup_targets
    chown 1000006 /home/alice
    run clean
    [ "$status" -ne 0 ]
    assert_targets_untouched
    [ "$(stat -c %u /home/alice)" = 1000006 ]
}

@test "clean 拿不到 subid.lock 時失敗並保留 subuid" {
    make_ranges
    cp /etc/subuid "$T/before"
    stub flock '
        lock=$(readlink "/proc/$$/fd/${!#}")
        [ "$lock" = /run/rootless-docker/subid.lock ] || exit 2
        touch "$T/subid-lock-busy"
        exit 1
    '
    run clean
    [ "$status" -ne 0 ]
    [ -f "$T/subid-lock-busy" ]
    cmp "$T/before" /etc/subuid
}

assert_stop_then_show() {
    local log
    log="$(calls)"
    [[ "$log" == *"systemctl stop user@1000005.service"*'systemctl show -p ActiveState --value user@1000005.service'* ]]
}

@test "clean 在刪除 data-root 之前停止 user@1000005.service" {
    make_data
    run clean
    [ "$status" -eq 0 ]
    assert_stop_then_show
    [ -f "$T/stopped-before-delete" ]
    [ ! -e "$root" ]
}

@test "clean 確認 ActiveState 為 failed 時繼續清理" {
    make_data
    export ACTIVE_STATE=failed
    run clean
    [ "$status" -eq 0 ]
    assert_stop_then_show
    [ ! -e "$root" ]
}

assert_state_rejected() {
    make_cleanup_targets
    run clean
    [ "$status" -ne 0 ]
    assert_stop_then_show
    [ "$(cat "$root/layer")" = layer ]
    cmp "$T/before" /etc/subuid
}

@test "clean 停止失敗且服務仍在執行時保留 data-root 與 subuid" {
    export STOP_FAIL=1 ACTIVE_STATE=active
    assert_state_rejected
}

@test "clean 停止成功但 ActiveState 仍為 active 時拒絕" {
    export ACTIVE_STATE=active
    assert_state_rejected
}

@test "clean 在 ActiveState 為 deactivating 時拒絕" {
    export ACTIVE_STATE=deactivating
    assert_state_rejected
}

@test "clean 在 ActiveState 為空字串時拒絕" {
    export ACTIVE_STATE=""
    assert_state_rejected
}

@test "clean 在 systemctl show 失敗時即使輸出 inactive 也拒絕" {
    export SHOW_RC=1
    assert_state_rejected
}

make_mountinfo() {
    export MOUNTINFO="$T/mountinfo"
    printf '42 31 0:39 / %s rw,relatime - tmpfs tmpfs rw\n' "$1" > "$MOUNTINFO"
}

@test "clean 拒絕 data-root 下的掛載點" {
    make_cleanup_targets
    mkdir "$root/sub"
    echo keep > "$root/sub/file"
    make_mountinfo "$root/sub"
    run clean
    [ "$status" -ne 0 ]
    assert_data_untouched
    [ "$(cat "$root/sub/file")" = keep ]
}

@test "clean 拒絕本身是掛載點的 data-root" {
    make_cleanup_targets
    make_mountinfo "$root"
    run clean
    [ "$status" -ne 0 ]
    assert_data_untouched
}

@test "clean 不受 uid 前綴相同的其他掛載點影響" {
    make_cleanup_targets
    mkdir "$data/10000055"
    make_mountinfo "$data/10000055"
    run clean
    [ "$status" -eq 0 ]
    [ ! -e "$root" ]
    [ -d "$data/10000055" ]
    cmp "$T/subuid.keep" /etc/subuid
    cmp "$T/subgid.keep" /etc/subgid
    [ ! -e /home/alice ]
}

@test "clean 拒絕 data-root 符號連結，保留目標內容" {
    mkdir "$data" "$T/target"
    chown 1000005 "$T/target"
    echo keep > "$T/target/file"
    ln -s "$T/target" "$root"
    chown -h 1000005 "$root"
    run clean
    [ "$status" -ne 0 ]
    [ -L "$root" ]
    [ "$(cat "$T/target/file")" = keep ]
}

@test "clean 拒絕其他人擁有的 data-root" {
    make_data
    chown 1000006 "$root"
    run clean
    [ "$status" -ne 0 ]
    [ "$(cat "$root/layer")" = layer ]
}

@test "survey 列出 data-root、subuid、subgid 和兩份 linger 清單中的 alice" {
    make_data
    make_ranges
    make_linger
    run survey
    [ "$status" -eq 0 ]
    [[ "$output" == *"$root"* ]]
    [[ "$output" == *"1000005:200000:65536"* ]]
    [[ "$output" == *"1000005:300000:65536"* ]]
    for file in auto-linger no-linger; do
        grep -F "$file" <<< "$output" | grep -w alice
    done
}

@test "survey 沒有家目錄且查不到 uid，仍有 auto-linger 時拒絕清理" {
    rmdir /home/alice
    mkdir "$config"
    echo alice > "$config/auto-linger"
    run survey
    [ "$status" -eq 1 ]
    [[ "$output" == *"auto-linger"* ]]
}

@test "clean 在未安裝 rootless docker 的節點成功且不建立相關檔案" {
    run clean
    [ "$status" -eq 0 ]
    for path in "$data" "$config" /etc/subuid /etc/subgid; do
        [ ! -e "$path" ]
        [ ! -L "$path" ]
    done
}
