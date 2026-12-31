#!/usr/bin/env bats

load helper

setup() {
    [ -f "${SSHD_GLOB_DOCKERENV:-/.dockerenv}" ] || skip "只在測試容器裡執行"
    common_setup
    if id -u admin-user >/dev/null 2>&1 || getent group admin-user >/dev/null \
        || [ -e /etc/ssh/sshd_config.d/10-test.conf ] || compgen -G '/etc/ssh/sshd_config.d/50-admin-user.conf*' >/dev/null; then
        echo "已經有 admin-user 或測試用的 drop-in,不覆蓋"
        return 1
    fi
    stub systemctl
    ssh-keygen -q -t ed25519 -N '' -C test-key -f "$T/key"
    SETUP_DONE=1
}
teardown() {
    [ "${SETUP_DONE:-}" = 1 ] || return 0
    reset_user
    rm -f /etc/ssh/sshd_config.d/10-test.conf
    common_teardown
}
reset_user() {
    if id -u admin-user >/dev/null 2>&1; then userdel -r admin-user; fi
    if getent group admin-user >/dev/null; then groupdel admin-user; fi
    rm -f /etc/ssh/sshd_config.d/50-admin-user.conf*
}
with() {
    reset_user
    printf '%s\n' "$1" > /etc/ssh/sshd_config.d/10-test.conf
    run bash /repo/onboard/admin-account.sh here --user admin-user --pubkey "$T/key.pub" --subnet 192.0.2.0/24
    echo "$1 -> $status: $output"
}

@test "sshd-glob:AllowUsers 的 * 與 ? 比對到管理帳號時通過" {
    with 'AllowUsers adm*'; [ "$status" -eq 0 ]
    with 'AllowUsers admin?user'; [ "$status" -eq 0 ]
    with 'AllowUsers *'; [ "$status" -eq 0 ]
}

@test "sshd-glob:DenyUsers 的 ? 比對到管理帳號時擋到" {
    with 'DenyUsers ad?in-user'; [ "$status" -ne 0 ]
    [[ "$output" == *"DenyUsers"* ]]
}

@test "sshd-glob:* 與 ? 要整串比對,不是部分符合" {
    with 'AllowUsers adm'; [ "$status" -ne 0 ]; [[ "$output" == *"AllowUsers"* ]]
    with 'AllowUsers admin?'; [ "$status" -ne 0 ]; [[ "$output" == *"AllowUsers"* ]]
    with 'DenyUsers *-use'; [ "$status" -eq 0 ]
}

@test "sshd-glob:. 是字面值,不當任意字元" {
    with 'AllowUsers admin.user'; [ "$status" -ne 0 ]; [[ "$output" == *"AllowUsers"* ]]
    with 'DenyUsers admin.user'; [ "$status" -eq 0 ]
}

@test "sshd-glob:[] 在 sshd 是字面值,不當字元集合" {
    with 'AllowUsers admin[-]user'; [ "$status" -ne 0 ]
    [[ "$output" == *"AllowUsers"* ]]
    with 'DenyUsers admin[-]user'; [ "$status" -eq 0 ]
    with 'DenyUsers [a]dmin-user'; [ "$status" -eq 0 ]
}

@test "sshd-glob:+() ?() !() 這類延伸樣式在 AllowUsers/DenyUsers 是字面值" {
    with 'AllowUsers +(admin-user)'; [ "$status" -ne 0 ]; [[ "$output" == *"AllowUsers"* ]]
    with 'AllowUsers ?(admin-)user'; [ "$status" -ne 0 ]; [[ "$output" == *"AllowUsers"* ]]
    with 'DenyUsers +(admin-user)'; [ "$status" -eq 0 ]
    with 'DenyUsers !(nobody)'; [ "$status" -eq 0 ]
}

@test "sshd-glob:@() 在 AllowGroups/DenyGroups 是字面值" {
    with 'AllowGroups @(sudo)'; [ "$status" -ne 0 ]; [[ "$output" == *"AllowGroups"* ]]
    with 'DenyGroups @(sudo)'; [ "$status" -eq 0 ]
}

@test "sshd-glob:AllowGroups/DenyGroups 的 * 與 ? 比對群組" {
    with 'AllowGroups s*'; [ "$status" -eq 0 ]
    with 'DenyGroups su?o'; [ "$status" -ne 0 ]
    [[ "$output" == *"DenyGroups"* ]]
}

@test "sshd-glob:AllowGroups/DenyGroups 的 . 與 [] 是字面值" {
    with 'AllowGroups su.o'; [ "$status" -ne 0 ]
    [[ "$output" == *"AllowGroups"* ]]
    with 'AllowGroups [s]udo'; [ "$status" -ne 0 ]; [[ "$output" == *"AllowGroups"* ]]
    with 'DenyGroups [s]udo'; [ "$status" -eq 0 ]
    with 'DenyGroups s.do'; [ "$status" -eq 0 ]
}

@test "sshd-glob:check 也用同一套比對" {
    reset_user
    bash /repo/onboard/admin-account.sh here --user admin-user --pubkey "$T/key.pub" --subnet 192.0.2.0/24
    printf 'AllowUsers admin[-]user\n' > /etc/ssh/sshd_config.d/10-test.conf
    run bash /repo/onboard/admin-account.sh check --user admin-user --subnet 192.0.2.0/24
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"AllowUsers"* ]]
    printf 'AllowUsers adm*\n' > /etc/ssh/sshd_config.d/10-test.conf
    run bash /repo/onboard/admin-account.sh check --user admin-user --subnet 192.0.2.0/24
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "sshd-glob:setup 在非容器環境 skip 時,teardown 不動真實位置的檔案" {
    useradd -m admin-user
    printf 'sentinel-a\n' > /etc/ssh/sshd_config.d/10-test.conf
    printf 'sentinel-b\n' > /etc/ssh/sshd_config.d/50-admin-user.conf
    before="$(sha256sum /etc/ssh/sshd_config /etc/ssh/sshd_config.d/10-test.conf /etc/ssh/sshd_config.d/50-admin-user.conf)"
    run env -u T SSHD_GLOB_DOCKERENV=/nonexistent bats -f 'AllowUsers 的' "$BATS_TEST_FILENAME"
    echo "$output"
    [[ "$output" == *"skip"* ]]
    [ "$(sha256sum /etc/ssh/sshd_config /etc/ssh/sshd_config.d/10-test.conf /etc/ssh/sshd_config.d/50-admin-user.conf)" = "$before" ]
    id admin-user
    [ -d /home/admin-user ]
}
