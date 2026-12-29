#!/usr/bin/env bats

setup() {
    T="$(mktemp -d)"; mkdir "$T/bin" "$T/tmp" "$T/work"; export T TMPDIR="$T/tmp"
    export PATH="$T/bin:$PATH"
}
teardown() { rm -rf "$T"; }

stub() { printf '#!/bin/sh\n%s\n' "$2" > "$T/bin/$1"; chmod +x "$T/bin/$1"; }
leaked() { grep -rl SECRETPW "$T/tmp" "$T/remote" "$T/work" 2>/dev/null; }

@test "遠端安裝中途失敗,查詢帳號密碼檔要刪掉" {
    mkdir "$T/remote"; echo SECRETPW > "$T/remote/bindpw"
    stub apt-get "exit 100"
    run bash -c 'source /repo/ldap/install-sssd-ldap.sh; APT_LOG="$T/apt.log"; nas_reachable() { :; }
        install_tool --from-deploy --yes --nas 192.0.2.10 --domain example.com --allow-groups lab-admins \
            --sudo-groups "" --bind-dn uid=ldap-reader,ou=people,dc=example,dc=com --bind-pw-file "$T/remote/bindpw"'
    [ "$status" -ne 0 ]
    [ ! -e "$T/remote/bindpw" ]
}

@test "遠端連不到 NAS 而停止時,密碼檔也要刪掉" {
    mkdir "$T/remote"; echo SECRETPW > "$T/remote/bindpw"
    run bash -c 'source /repo/ldap/install-sssd-ldap.sh; nas_reachable() { return 1; }
        install_tool --from-deploy --yes --nas 192.0.2.10 --domain example.com --allow-groups lab-admins \
            --sudo-groups "" --bind-dn uid=ldap-reader,ou=people,dc=example,dc=com --bind-pw-file "$T/remote/bindpw"'
    [ "$status" -ne 0 ]
    [ ! -e "$T/remote/bindpw" ]
}

@test "部署中斷時,遠端暫存目錄要刪掉" {
    run timeout 3 bash -c 'source /repo/ldap/install-sssd-ldap.sh
        WORK="$T/work"; echo SECRETPW > "$WORK/bindpw"; echo x > "$WORK/pw.0"
        T_HOST=(node); T_USER=(""); T_SHOW=(admin@node); T_ROOT=(0)
        r_ssh() { shift; case "$*" in *mktemp*) mkdir "$T/remote"; echo "$T/remote" ;; *) bash -c "$*" ;; esac; }
        r_scp() { cp "$3" "$4" "$T/remote/"; }
        r_ssh_in() { ls "$T/remote" > "$T/seen"; sleep 30; }
        cleanup_on_exit deploy_cleanup
        run_on 0'
    grep -q bindpw "$T/seen"
    [ ! -e "$T/remote" ]
}

query_interrupted() {
    stub ldapsearch 'sleep 30'
    timeout 2 bash -c 'source "$1"; WORK="$T/work"; LDAP_HOST=192.0.2.10
        cleanup_on_exit "$2"
        ldap_query_as uid=x SECRETPW -b dc=example,dc=com "(uid=x)"' _ "$1" "$2" || true
}

@test "查詢 LDAP 時中斷,密碼暫存檔要刪掉(install-sssd-ldap)" {
    query_interrupted /repo/ldap/install-sssd-ldap.sh deploy_cleanup
    [ -z "$(leaked)" ]
}

@test "查詢 LDAP 時中斷,密碼暫存檔要刪掉(cleanup-ldap-user)" {
    query_interrupted /repo/ldap/cleanup-ldap-user.sh cleanup
    [ -z "$(leaked)" ]
}

@test "在目標機器上直接安裝時中斷,密碼暫存檔要刪掉" {
    mkdir "$T/remote"; echo SECRETPW > "$T/remote/bindpw"
    stub apt-get ""; stub ldapsearch 'ls -R "$TMPDIR" > "$T/seen"; sleep 30'
    run timeout 3 bash -c 'source /repo/ldap/install-sssd-ldap.sh; APT_LOG="$T/apt.log"; nas_reachable() { :; }
        install_tool --from-deploy --yes --nas 192.0.2.10 --domain example.com --allow-groups lab-admins \
            --sudo-groups "" --bind-dn uid=ldap-reader,ou=people,dc=example,dc=com --bind-pw-file "$T/remote/bindpw"'
    [ -s "$T/seen" ]
    [ -z "$(leaked)" ]
}

signal_twice_during_cleanup() {
    stub ldapsearch 'touch "$T/in-query"; sleep 30'
    stub ssh 'case "$*" in *"-O exit"*) touch "$T/in-cleanup"; sleep 2 ;; esac'
    python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$T/work/cm-x"
    setsid bash -c 'source "$1"; WORK="$T/work"; LDAP_HOST=192.0.2.10
        cleanup_on_exit "$2"
        ldap_query_as uid=x SECRETPW -b dc=example,dc=com "(uid=x)"' _ "$1" "$2" &
    local pid=$! n=0
    until [ -e "$T/in-query" ] || [ $n -ge 100 ]; do sleep 0.1; n=$((n+1)); done
    kill -TERM -- "-$pid"
    n=0; until [ -e "$T/in-cleanup" ] || [ $n -ge 100 ]; do sleep 0.1; n=$((n+1)); done
    [ -e "$T/in-cleanup" ] && kill -TERM -- "-$pid" && touch "$T/second-sent"
    wait "$pid" || true
}

@test "清理途中再收到一次中斷,密碼暫存檔照樣刪掉(install-sssd-ldap)" {
    signal_twice_during_cleanup /repo/ldap/install-sssd-ldap.sh deploy_cleanup
    [ -e "$T/in-query" ]
    [ -e "$T/second-sent" ]
    [ -z "$(leaked)" ]
    [ ! -e "$T/work" ]
}

@test "清理途中再收到一次中斷,密碼暫存檔照樣刪掉(cleanup-ldap-user)" {
    signal_twice_during_cleanup /repo/ldap/cleanup-ldap-user.sh cleanup
    [ -e "$T/in-query" ]
    [ -e "$T/second-sent" ]
    [ -z "$(leaked)" ]
    [ ! -e "$T/work" ]
}

close_master_fails() {
    stub ssh 'case "$*" in *"-O exit"*) touch "$T/closed"; exit 255 ;; esac'
    python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$T/work/cm-x"
    echo SECRETPW > "$T/work/bindpw"
    bash -c 'set -e; source "$1"; set -e; WORK="$T/work"; "$2"' _ "$1" "$2" || true
}

@test "關閉 SSH 共用連線失敗時,密碼暫存檔照樣刪掉(install-sssd-ldap)" {
    close_master_fails /repo/ldap/install-sssd-ldap.sh deploy_cleanup
    [ -e "$T/closed" ]
    [ -z "$(leaked)" ]
    [ ! -e "$T/work" ]
}

@test "關閉 SSH 共用連線失敗時,密碼暫存檔照樣刪掉(cleanup-ldap-user)" {
    close_master_fails /repo/ldap/cleanup-ldap-user.sh cleanup
    [ -e "$T/closed" ]
    [ -z "$(leaked)" ]
    [ ! -e "$T/work" ]
}

@test "清理時先刪本機的密碼檔，再連線刪遠端暫存目錄" {
    run bash -c 'source /repo/ldap/install-sssd-ldap.sh
        WORK="$T/work"; echo SECRETPW > "$WORK/bindpw"; echo SECRETPW > "$WORK/pw.0"
        T_HOST=(node); T_RDIR[0]=/tmp/remote-x
        r_ssh() { ls "$WORK" > "$T/during-remote"; }
        deploy_cleanup'
    [ -e "$T/during-remote" ]
    [ -z "$(grep -E "bindpw|pw\.0" "$T/during-remote")" ]
    [ ! -e "$T/work" ]
}
