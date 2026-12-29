#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"; mkdir "$T/bin"; export PATH="$T/bin:$PATH"
    printf '#!/bin/sh\n' > "$T/bin/systemctl"; chmod +x "$T/bin/systemctl"
    mkdir -p /etc/sssd /var/lib/install-sssd-ldap
    echo '# Managed by install-sssd-ldap.sh (x).' > /etc/sssd/sssd.conf
    DEBIAN_FRONTEND=noninteractive pam-auth-update --enable mkhomedir
    grep -q pam_mkhomedir /etc/pam.d/common-session
}
teardown() { rm -rf "$T"; }

@test "安裝腳本啟用的 mkhomedir,移除後真的停用" {
    echo mkhomedir_enabled_by_us=1 > /var/lib/install-sssd-ldap/state
    run bash /repo/ldap/remove-sssd-ldap.sh here
    [ "$status" -eq 0 ]
    [ "$(grep -c pam_mkhomedir /etc/pam.d/common-session)" -eq 0 ]
}

@test "原本就啟用的 mkhomedir 不動" {
    : > /var/lib/install-sssd-ldap/state
    run bash /repo/ldap/remove-sssd-ldap.sh here
    [ "$status" -eq 0 ]
    grep -q pam_mkhomedir /etc/pam.d/common-session
}

@test "停用失敗時回報失敗並保留安裝紀錄,可以再跑一次" {
    echo mkhomedir_enabled_by_us=1 > /var/lib/install-sssd-ldap/state
    printf '#!/bin/sh\nexit 1\n' > "$T/bin/pam-auth-update"; chmod +x "$T/bin/pam-auth-update"
    run bash /repo/ldap/remove-sssd-ldap.sh here
    [ "$status" -ne 0 ]
    grep -q mkhomedir_enabled_by_us=1 /var/lib/install-sssd-ldap/state
}
