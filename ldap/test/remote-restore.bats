#!/usr/bin/env bats

load helper

setup() {
    common_setup
    export INSTALL_ALL_SECRETS="$T/secrets"
    mkdir "$INSTALL_ALL_SECRETS"
    for h in none fail ok; do echo secret > "$INSTALL_ALL_SECRETS/host-$h"; done
    stub scp
    stub ssh '
case "$1" in
    -V) echo OpenSSH_9.6p1; exit ;;
    -G) exit 0 ;;
esac
if [ -n "${PW_FILE:-}" ]; then
    [ "$("$SSH_ASKPASS")" = secret ] || exit 1
    echo login >> "$T/log/login"
fi
case "${!#}" in
    "id -un") echo alice ;;
    "id -u") echo 1000 ;;
    *fix-local-uid-restore*)
        if [[ "$*" == *" none "* ]]; then echo absent; exit "${PROBE_RC:-0}"; fi
        echo present ;;
    *mktemp*) echo /tmp/fake ;;
    *"fix-local-uid.sh restore"*) echo "$*" >> "$T/log/run"; [[ "$*" != *" fail "* ]] ;;
    *"sh -c "*) echo absent ;;
esac'
}
teardown() { common_teardown; }

@test "遠端沒有還原記錄不算失敗" {
    run bash /repo/ldap/fix-local-uid.sh restore --host alice@none --yes </dev/null
    [ "$status" -eq 0 ]
    [[ "$output" == *不用還原*alice@none* ]]
    [ ! -e "$T/log/run" ]
}

@test "遠端檢查斷線即使印出沒有記錄也算失敗" {
    export PROBE_RC=255
    run bash /repo/ldap/fix-local-uid.sh restore --host alice@none --yes </dev/null
    [ "$status" -eq 1 ]
    [[ "$output" == *無法檢查還原記錄* ]]
    [ ! -e "$T/log/run" ]
}

@test "遠端 dry-run 不問確認,只執行 restore --dry-run" {
    run bash /repo/ldap/fix-local-uid.sh restore --host alice@ok --dry-run </dev/null
    [ "$status" -eq 0 ]
    grep -q 'fix-local-uid.sh restore --dry-run$' "$T/log/run"
    [ "$(wc -l < "$T/log/run")" -eq 1 ]
    grep -q '^scp ' "$T/log/calls"
}

@test "遠端還原失敗回傳 1,下一台照做" {
    run bash /repo/ldap/fix-local-uid.sh restore --host alice@fail,alice@ok --yes </dev/null
    [ "$status" -eq 1 ]
    grep -q ' fail .*fix-local-uid.sh restore$' "$T/log/run"
    grep -q ' ok .*fix-local-uid.sh restore$' "$T/log/run"
}

@test "restore 沒有 --host 維持本機,遠端拒絕改號參數" {
    run bash -c 'source /repo/ldap/fix-local-uid.sh; CFG_HOSTS=ok; restore_tool() { echo "local $*"; }; main restore --dry-run'
    [ "$output" = "local --dry-run" ]
    for opt in --uid --merge-to-ldap; do
        run bash /repo/ldap/fix-local-uid.sh restore --host alice@ok "$opt" 5000 --yes
        [ "$status" -ne 0 ]
        [[ "$output" == *"$opt"* ]]
    done
    [ ! -e "$T/log/login" ]
}

@test "移除模組從密碼檔登入,不需要終端機" {
    for f in ldap/remove-sssd-ldap ldap/remove-nas-folders syslog/remove-syslog monitor/client/remove-node-exporter; do
        args=(--yes)
        [ "$f" != monitor/client/remove-node-exporter ] || args=()
        run bash "/repo/$f.sh" --host alice@ok "${args[@]}" </dev/null
        [ "$status" -eq 0 ]
        [ -s "$T/log/login" ]
        rm "$T/log/login"
    done
    ! grep -q secret "$T/log/calls" || false
}

@test "缺少密碼檔時直接停止" {
    for f in ldap/remove-sssd-ldap ldap/remove-nas-folders syslog/remove-syslog; do
        run timeout 10 bash "/repo/$f.sh" --host alice@missing --yes </dev/null
        [ "$status" -eq 1 ]
        [[ "$output" == *缺少*missing* ]]
    done
}
