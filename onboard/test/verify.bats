#!/usr/bin/env bats

load helper

setup() {
    common_setup
    cp -a /etc/sudoers "$T/sudoers.orig"
    printf 'root ALL=(ALL:ALL) ALL\n%%sudo ALL=(ALL:ALL) ALL\n@includedir /etc/sudoers.d\n' > /etc/sudoers
    rm -f /etc/sudoers.d/90-test /etc/ssh/sshd_config.d/50-opsadmin.conf
    useradd -m -s /bin/bash opsadmin
}
teardown() {
    cat "$T/sudoers.orig" > /etc/sudoers
    rm -f /etc/sudoers.d/90-test /etc/ssh/sshd_config.d/50-opsadmin.conf
    userdel -r opsadmin 2>/dev/null || true
    userdel -r olduser 2>/dev/null || true
    common_teardown
}
a() { bash /repo/onboard/verify.sh audit --admin opsadmin --subnet 192.0.2.0/24 "$@"; }

@test "verify audit:乾淨的設定通過" {
    run a
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "verify audit:NOPASSWD 列為問題" {
    printf 'opsadmin ALL=(ALL) NOPASSWD: ALL\n' > /etc/sudoers.d/90-test
    run a
    [ "$status" -ne 0 ]
    [[ "$output" == *"NOPASSWD"* ]]
}

@test "verify audit:sudoers 指向不存在的帳號列為問題" {
    printf 'ghostuser ALL=(ALL) ALL\n' > /etc/sudoers.d/90-test
    run a
    [ "$status" -ne 0 ]
    [[ "$output" == *"ghostuser"* ]]
}

@test "verify audit:sudoers 指向不是管理用的帳號或群組列為問題" {
    useradd -m olduser
    printf 'olduser ALL=(ALL) ALL\n%%users ALL=(ALL) ALL\n' > /etc/sudoers.d/90-test
    run a
    [ "$status" -ne 0 ]
    [[ "$output" == *"olduser"* ]]
    [[ "$output" == *"%users"* ]]
}

@test "verify audit:設定的 sudo 群組不算問題" {
    groupadd -f lab-sudo
    printf '%%lab-sudo ALL=(ALL:ALL) ALL\n' > /etc/sudoers.d/90-test
    run a --sudo-groups lab-sudo
    groupdel lab-sudo
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "verify audit:本機帳號有密碼且 SSH 接受密碼時列為問題" {
    useradd -m -s /bin/bash olduser
    echo 'olduser:Pw-123456' | chpasswd
    run a
    [ "$status" -ne 0 ]
    [[ "$output" == *"olduser"* ]]
}

@test "verify audit:只能用 key 的本機帳號不算問題" {
    echo 'opsadmin:Pw-123456' | chpasswd
    printf 'Match User opsadmin\n    AuthenticationMethods publickey\n    PasswordAuthentication no\n    KbdInteractiveAuthentication no\n' > /etc/ssh/sshd_config.d/50-opsadmin.conf
    run a
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "verify:可登入群組和類別不同時列為問題" {
    mkdir -p /etc/sssd
    printf '[domain/x]\nsimple_allow_groups = grp-a, grp-b\n' > /etc/sssd/sssd.conf
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 --allow-groups grp-a \
        --skip hostname,admin,tailscale,timesync,folders,docker,syslog,audit
    rm -rf /etc/sssd
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"grp-a"* ]]
}

@test "verify:可登入群組和類別相同時通過" {
    mkdir -p /etc/sssd
    printf '[domain/x]\nsimple_allow_groups = grp-b,grp-a\n' > /etc/sssd/sssd.conf
    stub systemctl
    stub getent 'exit 0'
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 --allow-groups grp-a,grp-b \
        --skip hostname,admin,tailscale,timesync,folders,docker,syslog,audit
    rm -rf /etc/sssd
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "verify:不該有共用資料夾卻還有時列為問題" {
    printf 'personal homes nas-home\nshared share nas-share\n' > /etc/nas-folders.conf
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 --no-shared \
        --skip hostname,admin,tailscale,timesync,ldap,docker,syslog,audit
    rm -f /etc/nas-folders.conf
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"共用資料夾"* ]]
}
