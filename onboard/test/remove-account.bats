#!/usr/bin/env bats

load helper

setup() {
    common_setup
    mkdir -p "$T/onb"
    cp /repo/onboard/remove-account.sh "$T/onb/" 2>/dev/null || true
    printf '#!/bin/bash\necho "admin-account.sh $*" >> %s/log/calls\nexit "$(cat %s/admin-rc 2>/dev/null || echo 0)"\n' "$T" "$T" > "$T/onb/admin-account.sh"
    printf '#!/bin/bash\nid installer >/dev/null 2>&1 && echo "host-audit.sh before" >> %s/log/calls\necho "host-audit.sh $*" >> %s/log/calls\nexit "$(cat %s/audit-rc 2>/dev/null || echo 0)"\n' "$T" "$T" "$T" > "$T/onb/host-audit.sh"
    stub pkill 'exit 1'
    useradd -m -s /bin/bash installer
    printf '#!/bin/bash\nif [ "$1 $2" = "passwd ldapuser" ]; then echo "ldapuser:*:20001:20001::/home/ldapuser:/bin/bash"; exit 0; fi\nexec /usr/bin/getent "$@"\n' > "$T/bin/getent"; chmod +x "$T/bin/getent"
    setup_done
}
teardown() {
    setup_ok || return 0
    userdel -r installer 2>/dev/null || true
    userdel localonly 2>/dev/null || true
    common_teardown
}
r() { bash "$T/onb/remove-account.sh" here --admin opsadmin --subnet 192.0.2.0/24 "$@"; }

@test "remove-account:管理帳號和 LDAP 帳號都確認過,先結束程序再連同家目錄刪除" {
    run r --user installer --ldap-user ldapuser
    echo "$output"
    [ "$status" -eq 0 ]
    ! id installer 2>/dev/null || false
    [ ! -e /home/installer ]
    calls | grep -qx 'admin-account.sh check --user opsadmin --subnet 192.0.2.0/24'
    calls | grep -qx 'pkill -KILL -u installer'
}

@test "remove-account:刪除後更新稽核規則,帳號已經不在時也更新" {
    run r --user installer --ldap-user ldapuser
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(calls | grep '^host-audit.sh')" = 'host-audit.sh refresh' ]
    run r --user installer --ldap-user ldapuser
    [ "$status" -eq 0 ]
    [ "$(calls | grep -c '^host-audit.sh refresh$')" -eq 2 ]
}

@test "remove-account:稽核規則更新失敗時說明帳號已刪除並回報失敗" {
    echo 1 > "$T/audit-rc"
    run r --user installer --ldap-user ldapuser
    echo "$output"
    [ "$status" -ne 0 ]
    ! id installer 2>/dev/null || false
    [[ "$output" == *"installer 已刪除"*"稽核規則"* ]]
}

@test "remove-account:管理帳號檢查沒過時不刪,停下說明" {
    echo 1 > "$T/admin-rc"
    run r --user installer --ldap-user ldapuser
    echo "$output"
    [ "$status" -ne 0 ]
    id installer
    [ -d /home/installer ]
    [[ "$output" == *"沒有刪"* ]]
    ! calls | grep -q pkill || false
}

@test "remove-account:查不到 LDAP 帳號時不刪" {
    run r --user installer --ldap-user nosuch-ldap
    echo "$output"
    [ "$status" -ne 0 ]
    id installer
    [[ "$output" == *"nosuch-ldap"* ]]
}

@test "remove-account:沒給 --ldap-user 時不刪" {
    run r --user installer
    [ "$status" -ne 0 ]
    id installer
}

@test "remove-account:不刪管理帳號、root 和系統帳號" {
    for u in opsadmin root daemon; do
        run r --user "$u" --ldap-user ldapuser
        [ "$status" -ne 0 ]
    done
    id daemon
}

@test "remove-account:帳號已經不在時只更新稽核規則,結束碼 0" {
    run r --user ghost-user --ldap-user ldapuser
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"已經沒有"* ]]
    ! calls | grep -q pkill || false
}

@test "remove-account:LDAP 檢查帳號只是本機帳號時不算 LDAP 查得到,不刪" {
    useradd -M localonly
    run r --user installer --ldap-user localonly
    echo "$output"
    [ "$status" -ne 0 ]
    id installer
    [[ "$output" == *"沒有刪"* ]]
    ! calls | grep -q pkill || false
}

@test "remove-account:userdel 刪不掉家目錄時算失敗,不說已刪除" {
    stub userdel '/usr/sbin/userdel "${@: -1}"; echo "userdel: error removing directory" >&2; exit 12'
    run r --user installer --ldap-user ldapuser
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" != *"已刪除"* ]]
    rm -rf /home/installer
}

@test "remove-account:帳號已經合併成 LDAP 帳號(不在 /etc/passwd)時不用刪,結束碼 0" {
    run r --user ldapuser --ldap-user ldapuser
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"不是本機帳號"* ]]
    ! calls | grep -q pkill || false
}

@test "remove-account:一併刪掉這個帳號在 /tmp 留下的上線暫存目錄" {
    d="$(mktemp -d /tmp/onboard.XXXXXX)"; : > "$d/bind"; chown -R installer "$d"
    o="$(mktemp -d /tmp/onboard.XXXXXX)"
    stub systemctl 'exit 0'
    run r --user installer --ldap-user ldapuser
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$d" ]
    [ -d "$o" ]
    rm -rf "$o"
}

@test "remove-account:正在執行的上線(systemd 的 onboard-*)用到的暫存目錄不刪" {
    d="$(mktemp -d /tmp/onboard.XXXXXX)"; chown installer "$d"
    stub systemctl "case \"\$*\" in *list-units*) echo 'onboard-t1.service loaded active running x' ;; *ExecStart*) echo '{ path=/bin/bash ; argv[]=/bin/bash $d/onboard/onboard.sh here ; }' ;; esac"
    run r --user installer --ldap-user ldapuser
    echo "$output"
    [ "$status" -eq 0 ]
    [ -d "$d" ]
    rm -rf "$d"
}

@test "remove-account:查不到 systemd 的狀態時,不刪 /tmp/onboard.*" {
    d="$(mktemp -d /tmp/onboard.XXXXXX)"; chown installer "$d"
    stub systemctl 'exit 1'
    run r --user installer --ldap-user ldapuser
    echo "$output"
    [ "$status" -eq 0 ]
    [ -d "$d" ]
    rm -rf "$d"
}
