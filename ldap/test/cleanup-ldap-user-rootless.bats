#!/usr/bin/env bats

load helper

setup() {
    common_setup
    data=/var/lib/rootless-docker
    config=/etc/rootless-docker
    export root="$data/1000005"
    for path in /home/alice "$data" "$config"; do
        [ ! -e "$path" ] && [ ! -L "$path" ] || skip "$path 已存在"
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
        echo "$*" >> "$T/log/systemctl"
        case "$*" in
            "stop user@1000005.service")
                [ ! -f "$root/layer" ] || touch "$T/stopped-before-delete"
                [ -z "${STOP_FAIL:-}" ] || exit 1 ;;
            is-active*sssd*) exit 0 ;;
            is-active*user@1000005.service*)
                [ -n "${STOP_FAIL:-}" ] || exit 3
                echo active ;;
        esac
        exit 0
    '
}

teardown() {
    [ -n "${T:-}" ] || return 0
    if setup_ok; then
        rm -rf /home/alice "$data" "$config"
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

@test "clean 在刪除 data-root 之前停止 user@1000005.service" {
    make_data
    run clean
    [ "$status" -eq 0 ]
    grep -Fx 'stop user@1000005.service' "$T/log/systemctl"
    [ -f "$T/stopped-before-delete" ]
    [ ! -e "$root" ]
}

@test "clean 停止失敗且服務仍在執行時保留 data-root 與 subuid" {
    make_ranges
    make_data
    cp /etc/subuid "$T/before"
    export STOP_FAIL=1
    run clean
    [ "$status" -ne 0 ]
    grep -Fx 'stop user@1000005.service' "$T/log/systemctl"
    grep -E '^is-active .*user@1000005\.service' "$T/log/systemctl"
    [ "$(cat "$root/layer")" = layer ]
    cmp "$T/before" /etc/subuid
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
