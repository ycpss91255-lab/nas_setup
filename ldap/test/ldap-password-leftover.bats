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
            --sudo-groups "" --bind-dn uid=reader,ou=people,dc=example,dc=com --bind-pw-file "$T/remote/bindpw"'
    [ "$status" -ne 0 ]
    [ ! -e "$T/remote/bindpw" ]
}

@test "遠端連不到 NAS 而停止時,密碼檔也要刪掉" {
    mkdir "$T/remote"; echo SECRETPW > "$T/remote/bindpw"
    run bash -c 'source /repo/ldap/install-sssd-ldap.sh; nas_reachable() { return 1; }
        install_tool --from-deploy --yes --nas 192.0.2.10 --domain example.com --allow-groups lab-admins \
            --sudo-groups "" --bind-dn uid=reader,ou=people,dc=example,dc=com --bind-pw-file "$T/remote/bindpw"'
    [ "$status" -ne 0 ]
    [ ! -e "$T/remote/bindpw" ]
}

@test "部署中斷時,遠端暫存目錄要刪掉" {
    run timeout 3 bash -c 'source /repo/ldap/install-sssd-ldap.sh
        WORK="$T/work"; echo SECRETPW > "$WORK/bindpw"; echo x > "$WORK/pw.0"
        T_HOST=(node); T_USER=(""); T_SHOW=(admin@node); T_ROOT=(0)
        r_ssh() {
            case "$2" in
                *mktemp*) mkdir "$T/remote"; echo /tmp/sssd-ldap.A1b2C3 ;;
                *"rm -rf"*"/tmp/sssd-ldap.A1b2C3"*) rm -rf "$T/remote" ;;
            esac
        }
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
            --sudo-groups "" --bind-dn uid=reader,ou=people,dc=example,dc=com --bind-pw-file "$T/remote/bindpw"'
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
        T_HOST=(node); T_RDIR[0]=/tmp/sssd-ldap.A1b2C3
        r_ssh() { ls "$WORK" > "$T/during-remote"; }
        deploy_cleanup'
    [ -e "$T/during-remote" ]
    [ -z "$(grep -E "bindpw|pw\.0" "$T/during-remote")" ]
    [ ! -e "$T/work" ]
}

interrupt_clean() {
    stub ssh 'case "$*" in
        *"-O exit"*) [ ! -e "$T/work/pw.0" ] || touch "$T/leaked"; touch "$T/closed" ;;
    esac'
    python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$T/work/cm-0"
    SIGNAL="$1" run bash -c '
        source /repo/ldap/cleanup-ldap-user.sh
        WORK="$T/work"; echo SECRETPW > "$WORK/pw.0"
        T_HOST=(node); T_USER=(admin); T_SHOW=(admin@node); T_ROOT=(0)
        r_ssh() {
            case "$2" in
                *mktemp*) echo /tmp/ldap-user-rm.A1b2C3 ;;
                *"rm -rf"*"/tmp/ldap-user-rm.A1b2C3"*) touch "$T/removed" ;;
            esac
        }
        r_scp() { :; }
        r_ssh_in() { touch "$T/running"; kill -s "$SIGNAL" "$$"; }
        cleanup_on_exit cleanup
        run_self 0 clean alice 1000005'
    [ "$status" -eq "$2" ]
    [ -e "$T/running" ]
    [ -e "$T/removed" ]
    [ -e "$T/closed" ]
    [ ! -e "$T/leaked" ]
    [ ! -e "$T/work" ]
}

@test "cleanup-ldap-user:INT 時刪遠端目錄、關閉 SSH 前刪密碼並清掉 WORK" {
    interrupt_clean INT 130
}

@test "cleanup-ldap-user:TERM 時刪遠端目錄、關閉 SSH 前刪密碼並清掉 WORK" {
    interrupt_clean TERM 143
}

@test "install-sssd-ldap:遠端刪除失敗且 stderr 寫不進去時仍刪除 WORK" {
    run bash -c 'source /repo/ldap/install-sssd-ldap.sh
        WORK="$T/work"; echo SECRETPW > "$WORK/bindpw"
        T_HOST=(node); T_RDIR[0]=/tmp/sssd-ldap.A1b2C3
        r_ssh() { echo "$2" > "$T/attempt"; return 255; }
        exec 2>/dev/full
        set -e
        deploy_cleanup'
    grep -q "rm -rf.*/tmp/sssd-ldap.A1b2C3" "$T/attempt"
    [ ! -e "$T/work" ]
}

ssh_keepalive() {
    stub ssh 'echo "$*"'
    run bash -c 'source "/repo/ldap/$1.sh"
        WORK="$T/work"; T_HOST=(node); T_USER=(admin)
        r_open 0' _ "$1"
    [ "$status" -eq 0 ]
    [[ " $output " == *" -o ServerAliveInterval=15 "* ]]
    [[ " $output " == *" -o ServerAliveCountMax=4 "* ]]
}

@test "install-sssd-ldap:SSH 每 15 秒確認連線且最多 4 次" {
    ssh_keepalive install-sssd-ldap
}

@test "remove-sssd-ldap:SSH 每 15 秒確認連線且最多 4 次" {
    ssh_keepalive remove-sssd-ldap
}

@test "cleanup-ldap-user:SSH 每 15 秒確認連線且最多 4 次" {
    ssh_keepalive cleanup-ldap-user
}

reject_remote_dir() {
    local path
    for path in "/tmp/x; rm -rf /" / "" /tmp/other.A1b2C3 "/tmp/$2.abc12" "/tmp/$2.abc1234" "/tmp/$2.abc_12"; do
        mkdir -p "$T/work"
        rm -f "$T/mktemp" "$T/used"
        BAD_DIR="$path" run bash -c '
            source "/repo/ldap/$1.sh"
            WORK="$T/work"; T_HOST=(node); T_USER=(admin); T_SHOW=(admin@node); T_ROOT=(1)
            r_ssh() {
                case "$2" in
                    *mktemp*) touch "$T/mktemp"; echo "$BAD_DIR" ;;
                    *) echo "$2" >> "$T/used" ;;
                esac
            }
            r_scp() { echo "$2" >> "$T/used"; return 1; }
            case "$1" in
                cleanup-ldap-user) cleanup_on_exit cleanup; run_self 0 survey alice ;;
                install-sssd-ldap) cleanup_on_exit deploy_cleanup; run_on 0 ;;
                remove-sssd-ldap) trap cleanup EXIT; run_on 0 ;;
            esac' _ "$1"
        echo "$1 [$path] $output"
        [ -e "$T/mktemp" ]
        [ "$status" -ne 0 ]
        [ ! -e "$T/used" ]
    done
}

@test "install-sssd-ldap:遠端 mktemp 路徑不合法時失敗且不 scp 或刪除" {
    reject_remote_dir install-sssd-ldap sssd-ldap
}

@test "remove-sssd-ldap:遠端 mktemp 路徑不合法時失敗且不 scp 或刪除" {
    reject_remote_dir remove-sssd-ldap sssd-ldap-rm
}

@test "cleanup-ldap-user:遠端 mktemp 路徑不合法時失敗且不 scp 或刪除" {
    reject_remote_dir cleanup-ldap-user ldap-user-rm
}

ca_backups() {
    mkdir -p "$T/ca/backup-1" "$T/ca/remove-1"
    echo SECRETPW > "$T/ca/backup-1/_etc_sssd_sssd.conf"
    echo SECRETPW > "$T/ca/remove-1/_etc_sssd_sssd.conf"
    echo BASE > "$T/ca/ldap.conf.orig"
    mkdir -p "$T/access/20270101-000000-1"
    echo SECRETPW > "$T/access/20270101-000000-1/sssd.conf"
}
remove_ldap_here() {
    stub systemctl 'case "$1" in is-active) echo inactive ;; is-enabled) exit 1 ;; esac'
    bash -c 'source /repo/ldap/remove-sssd-ldap.sh
        CA_STATE_DIR="$T/ca" ACCESS_STATE_DIR="$T/access" SSSD_CONF="$T/sssd.conf" SUDOERS_FILE="$T/sudoers" STATE_DIR="$T/state" STATE_FILE="$T/state/state"
        SSS_CACHE_DIRS=("$T/cache")
        remove_here'
}

@test "移除 LDAP 後,CA 腳本留下的 sssd.conf 備份要刪掉,ldap.conf 原檔保留,重跑不失敗" {
    ca_backups
    echo "# Managed by install-sssd-ldap.sh" > "$T/sssd.conf"
    run remove_ldap_here
    echo "$output"
    [ "$status" -eq 0 ]
    [ -z "$(grep -rl SECRETPW "$T/ca" "$T/access")" ]
    [ -e "$T/ca/ldap.conf.orig" ]
    run remove_ldap_here
    [ "$status" -eq 0 ]
}

@test "沒有 LDAP 安裝紀錄時,CA 腳本留下的 sssd.conf 備份也要刪掉" {
    ca_backups
    run remove_ldap_here
    echo "$output"
    [ "$status" -eq 0 ]
    [ -z "$(grep -rl SECRETPW "$T/ca" "$T/access")" ]
    [ -e "$T/ca/ldap.conf.orig" ]
}

remote_precheck() {
    stub systemctl ''
    bash -c 'source /repo/ldap/remove-sssd-ldap.sh
        CA_STATE_DIR="$T/ca" ACCESS_STATE_DIR="$T/access" SSSD_CONF="$T/sssd.conf" STATE_FILE="$T/state/state"
        T_HOST=(node); T_USER=(admin); T_SHOW=(admin@node); T_ROOT=(0)
        r_open() { :; }
        r_ssh() { sh -c "$2"; }
        precheck 0'
}

@test "遠端移除:LDAP 早已移除但還留著設定備份的主機,不能當成不用處理" {
    ca_backups
    rm -rf "$T/access"
    run remote_precheck
    echo "$output"
    [ "$status" -eq 0 ]
    rm "$T"/ca/*/_etc_sssd_sssd.conf
    run remote_precheck
    [ "$status" -eq 2 ]
}

@test "遠端移除:只剩權限同步留下的 sssd.conf 備份時,也要處理" {
    ca_backups
    rm -rf "$T/ca"
    run remote_precheck
    [ "$status" -eq 0 ]
}
