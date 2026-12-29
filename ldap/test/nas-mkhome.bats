#!/usr/bin/env bats

load helper

setup() {
    common_setup
    H="$T/homes"
    mkdir -p "$H"
}
teardown() { common_teardown; }

mk() { python3 /repo/ldap/nas-mkhome.py --homes "$H" "$@"; }
acl() { getfacl -cpn "$H/$1" | grep -E "^$2:"; }

@test "nas-mkhome:建立家目錄，擁有者、權限、ACL 和 QNAP 的一樣,group 是 ---" {
    run mk --entry alice:2001:1234
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"created alice"* ]]
    [ "$(stat -c '%u %g %a' "$H/alice")" = "2001 1234 770" ]
    [ "$(acl alice user)" = "$(printf 'user::rwx\nuser:2001:rwx')" ]
    [ "$(acl alice group)" = "$(printf 'group::---\ngroup:0:rwx')" ]
    [ "$(acl alice mask)" = "mask::rwx" ]
    [ "$(acl alice other)" = "other::---" ]
    [ "$(acl alice default:user)" = "$(printf 'default:user::rwx\ndefault:user:2001:rwx')" ]
    [ "$(acl alice default:group)" = "$(printf 'default:group::---\ndefault:group:0:rwx')" ]
    [ "$(acl alice default:mask)" = "default:mask::rwx" ]
    [ "$(acl alice default:other)" = "default:other::---" ]
}

@test "nas-mkhome:已經存在就不動" {
    mkdir "$H/bob"; chown 3000:3000 "$H/bob"; chmod 755 "$H/bob"; touch "$H/bob/keep"
    run mk --entry bob:2002:1234
    [ "$status" -eq 0 ]
    [[ "$output" == *"exists bob"* ]]
    [ "$(stat -c '%u %g %a' "$H/bob")" = "3000 3000 755" ]
    [ -e "$H/bob/keep" ]
    ! getfacl -cpn "$H/bob" | grep -q '^user:2002'
}

@test "nas-mkhome:同名的符號連結或檔案也算存在，不跟過去" {
    mkdir "$T/elsewhere"; ln -s "$T/elsewhere" "$H/carol"; touch "$H/dave"
    run mk --entry carol:2003:1234 --entry dave:2004:1234
    [ "$status" -eq 0 ]
    [[ "$output" == *"exists carol"* ]]
    [[ "$output" == *"exists dave"* ]]
    [ "$(stat -c '%u' "$T/elsewhere")" = "0" ]
}

@test "nas-mkhome:可以一次建多個，重跑結果一樣" {
    run mk --entry a1:2011:1234 --entry a2:2012:1234
    [ "$status" -eq 0 ]
    run mk --entry a1:2011:1234 --entry a2:2012:1234
    [ "$status" -eq 0 ]
    [[ "$output" == *"exists a1"* ]]
    [[ "$output" == *"exists a2"* ]]
    [ "$(stat -c '%u' "$H/a2")" = "2012" ]
}

@test "nas-mkhome:名稱或編號不正確就整批不做" {
    for e in ../x:2001:1234 .x:2001:1234 @x:2001:1234 'a b:2001:1234' x:abc:1234 x:2001: x:0:1234 x; do
        run mk --entry good:2001:1234 --entry "$e"
        [ "$status" -eq 2 ]
        [ ! -e "$H/good" ]
    done
}

@test "nas-mkhome:沒有 homes 資料夾或沒給帳號就結束碼 2" {
    run python3 /repo/ldap/nas-mkhome.py --homes "$T/nope" --entry x:2001:1234
    [ "$status" -eq 2 ]
    run mk
    [ "$status" -eq 2 ]
}
