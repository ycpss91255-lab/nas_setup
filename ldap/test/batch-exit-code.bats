#!/usr/bin/env bats

setup() {
    T="$(mktemp -d)"; mkdir "$T/bin"; export T
    export PATH="$T/bin:$PATH"
    printf 'ca\n' > "$T/ca.pem"; export LDAPTLS_CACERT="$T/ca.pem"
    printf '#!/bin/sh\necho "OpenSSH_9.6p1" >&2\n' > "$T/bin/ssh"
    cp "$T/bin/ssh" "$T/bin/scp"; cp "$T/bin/ssh" "$T/bin/ldapsearch"; chmod +x "$T/bin/"*
    printf '#!/bin/sh\nexit 0\n' > "$T/bin/systemctl"; chmod +x "$T/bin/systemctl"
    cat > "$T/fake.sh" <<'SH'
ask_hosts() {
    local h
    for h in $FAKE_HOSTS; do
        T_HOST+=("$h"); T_USER+=(""); T_SHOW+=("$h"); T_ROOT+=(0); T_CONFLICT+=(""); T_MERGE+=(""); T_INFO+=("uid=1000005"$'\n'"  sssd     快取")
    done
}
precheck() {
    REASON=""
    case "${T_HOST[$1]}" in
        skip*) REASON="SSH 密碼登入失敗"; return 1 ;;
        none*) REASON="沒有東西要處理"; return 2 ;;
    esac
}
run_on() { echo "RUN ${T_HOST[$1]}"; case "${T_HOST[$1]}" in fail*) return 1 ;; esac; }
run_self() { run_on "$1"; }
ask_nas() { :; }; check_nas() { :; }; nas_login() { :; }; choose_groups() { :; }; fetch_ldap_users() { :; }
confirm_deleted_on_nas() { :; }
SH
}
teardown() { rm -rf "$T"; }

in_tty() { script -qec "$1" /dev/null </dev/null; }
deploy() {
    case "$1" in
        install) FAKE_HOSTS="$2" INSTALL_ALL_SECRETS=x bash -c 'source /repo/ldap/install-sssd-ldap.sh; source "$T/fake.sh"; main --yes' ;;
        remove)  export FAKE_HOSTS="$2"; in_tty "bash -c 'source /repo/ldap/remove-sssd-ldap.sh; source $T/fake.sh; main --yes'" ;;
        cleanup) export FAKE_HOSTS="$2"; in_tty "bash -c 'source /repo/ldap/cleanup-ldap-user.sh; source $T/fake.sh; main --yes --user alice'" ;;
    esac
}

@test "全部成功時回傳 0" {
    for s in install remove cleanup; do
        run deploy "$s" "ok1 ok2"
        echo "$s: $output"
        [ "$status" -eq 0 ]
        [[ "$output" == *"RUN ok1"*"RUN ok2"* ]]
    done
}

@test "install-sssd-ldap:有一台失敗就回傳非零,其他台照做" {
    run deploy install "fail1 ok1"
    [ "$status" -ne 0 ]
    [[ "$output" == *"RUN ok1"* ]]
}

@test "install-sssd-ldap:有一台跳過就回傳非零" {
    run deploy install "ok1 skip1"
    [ "$status" -ne 0 ]
    [[ "$output" == *"RUN ok1"* ]]
}

@test "remove-sssd-ldap:有一台失敗就回傳非零" {
    run deploy remove "fail1 ok1"
    [ "$status" -ne 0 ]
    [[ "$output" == *"RUN ok1"* ]]
}

@test "remove-sssd-ldap:有一台跳過就回傳非零" {
    run deploy remove "ok1 skip1"
    [ "$status" -ne 0 ]
}

@test "remove-sssd-ldap:不用移除的機器不算失敗" {
    run deploy remove "ok1 none1"
    [ "$status" -eq 0 ]
    [[ "$output" != *"RUN none1"* ]]
    run deploy remove "none1 none2"
    [ "$status" -eq 0 ]
    [[ "$output" == *不用移除*none1*不用移除*none2* ]]
    [[ "$output" != *RUN* ]]
}

@test "cleanup-ldap-user:有一台失敗就回傳非零" {
    run deploy cleanup "fail1 ok1"
    [ "$status" -ne 0 ]
    [[ "$output" == *"RUN ok1"* ]]
}

@test "cleanup-ldap-user:有一台跳過就回傳非零" {
    run deploy cleanup "ok1 skip1"
    [ "$status" -ne 0 ]
}

@test "cleanup-ldap-user:沒有東西要清的機器不算失敗" {
    run deploy cleanup "ok1 none1"
    [ "$status" -eq 0 ]
    [[ "$output" != *"RUN none1"* ]]
    run deploy cleanup "none1"
    [ "$status" -eq 0 ]
}

@test "cleanup-ldap-user:目標機器上沒有東西時 survey 回傳 2,拒絕處理時回傳 1" {
    run bash /repo/ldap/cleanup-ldap-user.sh survey nobody-here
    [ "$status" -eq 2 ]
    run bash /repo/ldap/cleanup-ldap-user.sh survey daemon
    [ "$status" -eq 1 ]
}

install_all() {
    mkdir -p "$T/r/ldap" "$T/r/syslog" "$T/r/monitor/client"
    cp /repo/ldap/install-all.sh "$T/r/ldap/"
    local s
    for s in ldap/install-sssd-ldap ldap/fix-local-uid ldap/install-nas-folders syslog/install-syslog \
             monitor/client/install-node-exporter ldap/install-docker-access; do
        printf '#!/bin/bash\necho "STEP %s"\n[ "$FAIL" != "%s" ]\n' "${s##*/}" "${s##*/}" > "$T/r/$s.sh"
    done
    printf 'a\nb\nc\n' | FAIL="$1" bash "$T/r/ldap/install-all.sh" --scan-user reader --nas 192.0.2.10 --domain example.com \
        --host admin@192.0.2.21 --ldap-admin alice --allow-groups g --sudo-groups g -y --password-stdin
}

@test "install-all:每一步成功才算全部完成" {
    run install_all none
    [ "$status" -eq 0 ]
    [[ "$output" == *"STEP install-docker-access"*"全部完成"* ]]
}

@test "install-all:任何一步回傳非零就停止,並告訴你從哪一步重跑" {
    n=0
    for s in install-sssd-ldap fix-local-uid install-nas-folders install-syslog install-node-exporter install-docker-access; do
        n=$((n+1))
        run install_all "$s"
        echo "$s: $output"
        [ "$status" -ne 0 ]
        [[ "$output" != *"全部完成"* ]]
        [[ "$output" == *"--from $n"* ]]
    done
}

precheck_with() {
    local script="$1" out="$2" rc="$3"
    FAKE_OUT="$out" FAKE_RC="$rc" bash -c '
        source "/repo/ldap/'"$script"'"
        WORK="$T"; : > "$T/pw.0"
        T_HOST=(h0); T_SHOW=(admin@h0); T_ROOT=(0); T_USER=(admin); T_INFO=("")
        r_open() { :; }
        r_scp() { :; }
        r_ssh() {
            case "$2" in
                "id -u") echo 1000 ;;
                *mktemp*) echo /tmp/ldap-user-rm.A1b2C3 ;;
                "rm -rf"*) : ;;
                *) [ -z "$FAKE_OUT" ] || echo "$FAKE_OUT"; return "$FAKE_RC" ;;
            esac
        }
        r_ssh_in() {
            cat >/dev/null
            case "$2" in
                *"-v") return 0 ;;
                "sudo "*) echo sudo >> "$T/how" ;;
            esac
            [ -z "$FAKE_OUT" ] || echo "$FAKE_OUT"
            return "$FAKE_RC"
        }
        TARGET_USER=alice
        rc=0; precheck 0 || rc=$?
        echo "RC=$rc REASON=$REASON"'
}

@test "remove-sssd-ldap:最後的檢查 ssh 斷線或 sudo 失敗時算跳過,不是不用移除" {
    for rc in 255 1; do
        run precheck_with remove-sssd-ldap.sh "" "$rc"
        echo "rc=$rc: $output"
        [[ "$output" == *"RC=1 "* ]]
        [[ "$output" != *"不需要移除"* ]]
    done
}

@test "remove-sssd-ldap:遠端明確回報沒裝才算不用移除,回報有裝才繼續" {
    run precheck_with remove-sssd-ldap.sh "absent" 0
    echo "$output"
    [[ "$output" == *"RC=2 "*"不需要移除"* ]]
    run precheck_with remove-sssd-ldap.sh "installed" 0
    echo "$output"
    [[ "$output" == *"RC=0 "* ]]
    [ "$(cat "$T/how")" = $'sudo\nsudo' ]
    run precheck_with remove-sssd-ldap.sh "garbage" 0
    echo "$output"
    [[ "$output" == *"RC=1 "* ]]
}

@test "cleanup-ldap-user:survey 結束碼是 2 但沒有明確回報沒東西時算跳過" {
    for rc in 2 255 1; do
        run precheck_with cleanup-ldap-user.sh "bash: syntax error" "$rc"
        echo "rc=$rc: $output"
        [[ "$output" == *"RC=1 "* ]]
    done
}

@test "cleanup-ldap-user:survey 明確回報沒東西才算不用清" {
    run bash -c 'bash /repo/ldap/cleanup-ldap-user.sh survey nobody-here 2>&1'
    [ "$status" -eq 2 ]
    out="$output"
    run precheck_with cleanup-ldap-user.sh "$out" 2
    echo "$output"
    [[ "$output" == *"RC=2 "* ]]
}

@test "cleanup-ldap-user:survey 查詢帳號資料出錯時不能算沒東西" {
    printf '#!/bin/sh\nexit 1\n' > "$T/bin/getent"; chmod +x "$T/bin/getent"
    run bash /repo/ldap/cleanup-ldap-user.sh survey nobody-here
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" != *"nothing-left"* ]]
    [[ "$output" == *"getent 結束碼 1"* ]]
}

remove_real_check() {
    bash -c '
        source /repo/ldap/remove-sssd-ldap.sh
        WORK="$T"; : > "$T/pw.0"
        STATE_FILE="$T/state"; SSSD_CONF="$T/sssd.conf"
        T_HOST=(h0); T_SHOW=(admin@h0); T_ROOT=(1); T_USER=(admin); T_INFO=("")
        r_open() { :; }
        r_ssh() { case "$2" in "id -u") echo 0 ;; *) bash -c "$2" ;; esac; }
        rc=0; precheck 0 || rc=$?; echo "RC=$rc"; echo "$REASON"
    '
}

@test "remove-sssd-ldap:實際的遠端檢查分得出有裝、沒裝、讀不到" {
    printf '# Managed by install-sssd-ldap.sh\n' > "$T/sssd.conf"
    run remove_real_check; echo "$output"; [[ "$output" == *"RC=0"* ]]
    printf '[sssd]\n' > "$T/sssd.conf"
    run remove_real_check; echo "$output"; [[ "$output" == *"RC=2"* ]]
    rm "$T/sssd.conf"
    run remove_real_check; echo "$output"; [[ "$output" == *"RC=2"* ]]
    printf '#!/bin/sh\nexit 1\n' > "$T/bin/head"; chmod +x "$T/bin/head"
    printf '# Managed by install-sssd-ldap.sh\n' > "$T/sssd.conf"
    run remove_real_check; echo "$output"; [[ "$output" == *"RC=1"* ]]
}

@test "cleanup-ldap-user:survey 用 uid 反查帳號出錯時停止" {
    printf '#!/bin/sh\ncase "$2" in nobody-here) echo "nobody-here:x:1000005:1000005::/home/nobody-here:/bin/sh" ;; *) exit 1 ;; esac\n' > "$T/bin/getent"; chmod +x "$T/bin/getent"
    run bash /repo/ldap/cleanup-ldap-user.sh survey nobody-here
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"查詢 uid 1000005 的帳號資料失敗"* ]]
}

@test "cleanup-ldap-user:sssd 沒在執行時 survey 不能算沒東西" {
    printf '#!/bin/sh\nexit 3\n' > "$T/bin/systemctl"
    run bash /repo/ldap/cleanup-ldap-user.sh survey nobody-here
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"sssd 沒在執行"* ]]
}

@test "cleanup-ldap-user:查不到 uid 但還有以名稱存放的 mail 時不能算沒東西" {
    mkdir -p /var/mail; : > /var/mail/nobody-here-mail
    run bash /repo/ldap/cleanup-ldap-user.sh survey nobody-here-mail
    rm -f /var/mail/nobody-here-mail
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"/var/mail/nobody-here-mail"* ]]
}

nothing_to_remove() {
    export FAKE_HOSTS="$2"
    run in_tty "bash -c 'source /repo/$1.sh; source $T/fake.sh; main --yes'"
    [ "$status" -eq "$3" ]
    [[ "$output" == *不用移除*none1* ]]
    [[ "$output" != *RUN* ]]
    if [ "$3" = 1 ]; then
        [[ "$output" == *跳過*skip1* ]]
    else
        [[ "$output" == *不用移除*none2* ]]
    fi
}

@test "remove-sssd-ldap:沒有可移除但有跳過時回傳 1" {
    nothing_to_remove ldap/remove-sssd-ldap "none1 skip1" 1
}

@test "remove-nas-folders:全部沒裝過時回傳 0" {
    nothing_to_remove ldap/remove-nas-folders "none1 none2" 0
}

@test "remove-nas-folders:沒有可移除但有跳過時回傳 1" {
    nothing_to_remove ldap/remove-nas-folders "none1 skip1" 1
}

@test "remove-syslog:全部沒裝過時回傳 0" {
    nothing_to_remove syslog/remove-syslog "none1 none2" 0
}

@test "remove-syslog:沒有可移除但有跳過時回傳 1" {
    nothing_to_remove syslog/remove-syslog "none1 skip1" 1
}
