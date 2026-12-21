#!/usr/bin/env bats

setup() {
    T="$(mktemp -d)"; mkdir "$T/bin"; export T
    export PATH="$T/bin:$PATH"
    printf '#!/bin/sh\necho "OpenSSH_9.6p1" >&2\n' > "$T/bin/ssh"
    cp "$T/bin/ssh" "$T/bin/scp"; cp "$T/bin/ssh" "$T/bin/ldapsearch"; chmod +x "$T/bin/"*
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
    run deploy remove "none1"
    [ "$status" -eq 0 ]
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
    printf 'a\nb\nc\n' | FAIL="$1" bash "$T/r/ldap/install-all.sh" --nas 192.0.2.10 --domain example.com \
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
