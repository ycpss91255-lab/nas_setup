#!/usr/bin/env bats

choose() {
    bash -c 'source /repo/ldap/install-sssd-ldap.sh
        fetch_groups() { printf "%s\n" "Domain Users" lab-admins lab-users; }
        GROUP_BASE="ou=group,dc=example,dc=com"; LDAP_HOST=192.0.2.10
        ALLOW_GROUPS="$1"; SUDO_GROUPS="$2"; SUDO_GROUPS_SET=1
        choose_groups test-node; echo "sudo=[$SUDO_GROUPS]"' _ "$1" "$2"
}

@test "sudo 群組存在時通過" {
    run choose "lab-admins,lab-users" "lab-admins"
    [ "$status" -eq 0 ]
    [[ "$output" == *"sudo=[lab-admins]"* ]]
}

@test "不給 sudo 群組時通過" {
    run choose "lab-users" ""
    [ "$status" -eq 0 ]
}

@test "sudo 群組在 NAS 上不存在就停止" {
    run choose "lab-admins" "lab-admin"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NAS 上沒有群組 lab-admin"* ]]
}

@test "Domain Users 不能當 sudo 群組" {
    run choose "lab-admins" "Domain Users"
    [ "$status" -ne 0 ]
    [[ "$output" == *"不能使用"* ]]
}
