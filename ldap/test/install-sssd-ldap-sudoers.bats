#!/usr/bin/env bats

setup() { T="$(mktemp -d)"; }
teardown() { rm -rf "$T"; }

write() {
    bash -c 'source /repo/ldap/install-sssd-ldap.sh
        SUDOERS_FILE="$1/90-ldap-groups"; SUDO_GROUPS="$2"; write_sudoers' _ "$T" "$1"
}

@test "有 sudo 群組時寫入 sudoers" {
    run write "lab-admins,lab-users"
    [ "$status" -eq 0 ]
    grep -qx '%lab-admins ALL=(ALL:ALL) ALL' "$T/90-ldap-groups"
    grep -qx '%lab-users ALL=(ALL:ALL) ALL' "$T/90-ldap-groups"
}

@test "重跑時取消所有 sudo 群組,舊的 sudoers 要刪掉" {
    write "lab-admins"
    [ -f "$T/90-ldap-groups" ]
    run write ""
    [ "$status" -eq 0 ]
    [ ! -e "$T/90-ldap-groups" ]
}

@test "本來就沒有 sudoers 時,不給 sudo 群組也成功" {
    run write ""
    [ "$status" -eq 0 ]
    [ ! -e "$T/90-ldap-groups" ]
}
