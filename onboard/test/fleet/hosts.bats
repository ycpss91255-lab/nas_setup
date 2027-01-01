#!/usr/bin/env bats

setup() {
    unset K
    [ -n "${FLEET_KEY:-}" ] || skip "要用 onboard/test/fleet-run.sh 執行"
    K=$(mktemp)
    install -m 600 "$FLEET_KEY" "$K"
    O=(--identity "$K" --ssh-opt StrictHostKeyChecking=no --ssh-opt UserKnownHostsFile=/dev/null --ssh-opt LogLevel=ERROR --ssh-opt ConnectTimeout=5 --login root)
}
teardown() { [ -z "${K:-}" ] || rm -f -- "$K"; }
f() { bash /repo/onboard/fleet.sh --admin admin-user --subnet 192.0.2.0/24 "${O[@]}" --hosts "$@"; }
r() { ssh -i "$K" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "root@$1" "${@:2}"; }

@test "fleet 多台:一致的兩台結束碼 0" {
    run f host-a,host-b
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^| host-a | Ubuntu' <<< "$output"
    grep -q '^| host-b | Ubuntu' <<< "$output"
    same="$(sed -n '/每台都相同的項目/,$p' <<< "$output")"
    grep -q 'authorized_keys' <<< "$same"
    grep -q 'drop-in' <<< "$same"
    grep -q '網段內' <<< "$same"
}

@test "fleet 多台:有偏差的主機列出每一項,結束碼 2" {
    run f host-a,host-b,host-c --allow-groups grp-a,grp-b
    echo "$output"
    [ "$status" -eq 2 ]
    dev="$(sed -n '/偏差清單/,$p' <<< "$output")"
    grep -q 'host-c.*bob' <<< "$dev"
    grep -q 'host-c.*NOPASSWD' <<< "$dev"
    grep -q 'host-c.*ghost' <<< "$dev"
    grep -q 'host-c.*old-admin' <<< "$dev"
    grep -q 'host-c.*authorized_keys' <<< "$dev"
    ! grep -q 'host-a' <<< "$dev" || false
    ! grep -q 'host-b' <<< "$dev" || false
}

@test "fleet 多台:連不上的主機標示出來,結束碼 3" {
    run f host-a,host-x
    echo "$output"
    [ "$status" -eq 3 ]
    grep -q '^| host-x | 連不上' <<< "$output"
}

@test "fleet 多台:目標上沒有留下檔案" {
    r host-b 'touch /run/fleet-mark'; sleep 1
    run f host-b
    [ "$status" -eq 0 ]
    left="$(r host-b 'find /etc /home /tmp /var/tmp -xdev -newer /run/fleet-mark 2>/dev/null')"
    echo "$left"
    [ -z "$left" ]
}

@test "fleet 多台:不是 root 登入時由目標的 sudo 問密碼" {
    cmd="bash /repo/onboard/fleet.sh --admin admin-user --subnet 192.0.2.0/24 --identity $K --ssh-opt StrictHostKeyChecking=no --ssh-opt UserKnownHostsFile=/dev/null --ssh-opt LogLevel=ERROR --login alice --hosts host-a"
    run bash -c "{ sleep 4; printf 'fleet-test-pw\\n'; sleep 10; } | script -qefc '$cmd' /dev/null"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"[sudo]"* ]]
    grep -q '^| host-a | Ubuntu' <<< "$(tr -d '\r' <<< "$output")"
}
