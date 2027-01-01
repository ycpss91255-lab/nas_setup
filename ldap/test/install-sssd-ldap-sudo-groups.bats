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

@test "sudo 群組不在可登入的群組裡就停止，並說明怎麼改" {
    run choose "lab-users" "lab-admins"
    [ "$status" -ne 0 ]
    [[ "$output" == *"lab-admins"*"--allow-groups"*"--sudo-groups"* ]]
}

@test "多個 sudo 群組只要有一個不在可登入的群組裡就停止" {
    run choose "lab-admins" "lab-admins,lab-users"
    [ "$status" -ne 0 ]
    [[ "$output" == *"lab-users"*"--allow-groups"* ]]
}

@test "清單的逗號後面有空白時，仍能比對可登入的群組" {
    run choose "lab-admins, lab-users" "lab-users, lab-admins"
    [ "$status" -eq 0 ]
}

@test "用選單選的 sudo 群組也經過同一個檢查" {
    run bash -c 'source /repo/ldap/install-sssd-ldap.sh
        fetch_groups() { printf "%s\n" lab-admins lab-users; }
        pick_groups() { echo lab-admins; }
        GROUP_BASE="ou=group,dc=example,dc=com"; LDAP_HOST=192.0.2.10
        ALLOW_GROUPS=lab-users; SUDO_GROUPS_SET=0
        choose_groups test-node'
    [ "$status" -ne 0 ]
    [[ "$output" == *"lab-admins"*"--allow-groups"* ]]
}
