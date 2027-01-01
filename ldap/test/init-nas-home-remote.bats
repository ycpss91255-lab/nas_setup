#!/usr/bin/env bats

load helper

setup() {
    common_setup
    for path in /sbin/getcfg /share/homes; do
        [ ! -e "$path" ] && [ ! -L "$path" ] || skip "$path 已存在"
    done
    setup_done
    if [ ! -d /share ]; then
        mkdir /share
        touch "$T/created-share"
    fi
    mkdir /share/homes
    printf '#!/bin/sh\necho dc=example,dc=com\n' > /sbin/getcfg
    chmod +x /sbin/getcfg
    password='Secret $pw!42'
    printf '%s\n' "$password" > "$T/pw"
    chmod 600 "$T/pw"

    stub ssh '
        [ "$1" = -T ] && shift
        [ "$1" = nas ] || exit 255
        shift
        exec sh -c "$*"
    '
    stub ldapsearch '
        set -eu
        printf "%s\n" "$@" >> "$T/log/ldap-args"
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -y) shift; file=$1 ;;
                *"(uid="*")"*) name=${1#*"(uid="}; name=${name%%")"*} ;;
            esac
            shift
        done
        echo "$file" > "$T/log/path"
        stat -c %a "$file" > "$T/log/mode"
        cat "$file" > "$T/log/content"
        [ -z "${LDAP_FAIL:-}" ] || exit 49
        case "$name" in
            alice) uid=2001 ;;
            Bob) name=bob; uid=2002 ;;
            ghost) exit 0 ;;
            *) exit 2 ;;
        esac
        printf "dn: uid=%s,ou=people,dc=example,dc=com\nuid: %s\nuidNumber: %s\ngidNumber: 1234\n" "$name" "$name" "$uid"
    '
    stub docker '
        set -eu
        while [ "$1" != -v ]; do shift; done
        homes=${2%:/h}
        [ "$2" = "$homes:/h" ] && [ "$homes" = /share/homes ] || exit 2
        shift 3
        [ "$1 $2 $3 $4" = "python3 - --homes /h" ] || exit 2
        shift 4
        exec python3 - --homes "$homes" "$@"
    '
}

teardown() {
    if setup_ok; then
        rm -f /sbin/getcfg
        rm -rf /share/homes
        if [ -f "$T/created-share" ]; then rmdir /share; fi
    fi
    common_teardown
}

init_home() {
    bash /repo/ldap/init-nas-home.sh --nas nas --bind-user reader --bind-pw-file "$T/pw" --user "$1"
}

check_password() {
    local file
    read -r file < "$T/log/path"
    [ -n "$file" ]
    [ ! -e "$file" ]
    [ "$(cat "$T/log/mode")" = 600 ]
    printf '%s' "$password" | cmp - "$T/log/content"
    [[ "$(cat "$T/log/ldap-args")" != *"$password"* ]]
    [[ "$(calls)" != *"$password"* ]]
    [[ "$output" != *"$password"* ]]
}

reference_home() {
    mkdir /share/homes/reference
    run python3 /repo/ldap/nas-mkhome.py --homes /share/homes/reference --entry alice:2001:1234
    if [[ "$output" == *"[Errno 95]"* ]]; then skip "檔案系統不支援 ACL"; fi
    [ "$status" -eq 0 ]
}

metadata() {
    stat -c '%u %g %a' "$1"
    python3 - "$1" <<'PY'
import os, sys
for key in ("system.posix_acl_access", "system.posix_acl_default"):
    print(os.getxattr(sys.argv[1], key).hex())
PY
}

@test "遠端查詢只用 600 暫存檔傳密碼，沒有換行，查完刪除" {
    run init_home ghost
    [ "$status" -eq 1 ]
    [[ "$output" == *"ghost:LDAP"* ]]
    check_password
}

@test "遠端 ldapsearch 失敗也刪除密碼檔，不呼叫 docker" {
    export LDAP_FAIL=1
    run init_home alice
    [ "$status" -ne 0 ]
    check_password
    [[ "$(calls)" != *"docker "* ]]
}

@test "遠端只建立 alice，查無 ghost 和大小寫不同的 Bob 都列為失敗" {
    reference_home
    run init_home alice,ghost,Bob
    [ "$status" -eq 1 ]
    [[ "$output" == *"建立    alice"* ]]
    [[ "$output" == *"失敗    ghost:"* ]]
    [[ "$output" == *"失敗    Bob:"* ]]
    grep -F "(uid=ghost)" "$T/log/ldap-args"
    grep -F "(uid=Bob)" "$T/log/ldap-args"
    [ -d /share/homes/alice ]
    [ ! -e /share/homes/ghost ]
    [ ! -e /share/homes/Bob ]
    [ ! -e /share/homes/bob ]
}

@test "遠端建立的擁有者、群組、權限和 ACL 與直接執行相同，重跑保留內容" {
    reference_home
    run init_home alice
    [ "$status" -eq 0 ]
    metadata /share/homes/reference/alice > "$T/expected"
    metadata /share/homes/alice > "$T/actual"
    cmp "$T/expected" "$T/actual"
    echo keep > /share/homes/alice/file

    run init_home alice
    [ "$status" -eq 0 ]
    [[ "$output" == *"已存在  alice"* ]]
    [ "$(cat /share/homes/alice/file)" = keep ]
    metadata /share/homes/alice > "$T/actual"
    cmp "$T/expected" "$T/actual"
}
