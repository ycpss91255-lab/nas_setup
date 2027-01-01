#!/usr/bin/env bats

setup() {
    export ZABBIX_DIR="$(mktemp -d)"
    export DOCKER="$ZABBIX_DIR/docker"
    export ENTRY="outer inner" SETUP=setup NETWORK=internal ENTRY_TIMEOUT=0
    unset SYSLOG_HOST DB SESSION_COUNT EXPECTED_DB
    cd "$ZABBIX_DIR"
    script="$BATS_TEST_DIRNAME/../zabbix/zabbix-lockdown.sh"
    mkdir secrets
    echo Example-secret > secrets/admin_password
    echo SYSLOG_HOST=logs > alert.env
    touch zabbix-revoke.py calls outer inner zabbix-db test-db
    cat > docker <<'SH'
#!/bin/sh
set -eu
echo "$*" >> calls
case "$1" in
    inspect)
        case "$*" in
            *Image*) echo sha256:setup ;;
            *ExitCode*) echo "${CODE:-0}" ;;
            *Health*) if [ -f "$4" ]; then echo "${HEALTH:-healthy}"; else echo stopped; fi ;;
            *Running*)
                [ "$4" != "${MISSING:-}" ] || exit 1
                if [ -f "$4" ]; then echo true; else echo false; fi ;;
            *) [ "$2" != "${MISSING:-}" ] ;;
        esac ;;
    stop)
        echo stop >> order
        if [ -z "${STUCK:-}" ]; then rm -f outer inner; fi ;;
    exec)
        [ "$2" = "${EXPECTED_DB:-zabbix-db}" ] && [ "$3" = psql ] || exit 1
        shift 3
        for option in '-U zabbix' '-d zabbix' '-X' '-v ON_ERROR_STOP=1'; do
            case " $* " in
                *" $option "*) ;;
                *) exit 1 ;;
            esac
        done
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -*c) shift; break ;;
            esac
            shift
        done
        sql=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr '[:space:]' ' ' | sed 's/  */ /g;s/^ //;s/ *;* *$//')
        case "$sql" in
            'delete from sessions')
                echo delete >> order
                [ "${FAIL:-}" != delete ] ;;
            *'count('*'from sessions'*'users'*'userid'*)
                case "$1" in *"'Admin'"*) ;; *) exit 1 ;; esac
                case "$sql" in
                    *'not exists'*|*'not in'*|*'left '*'is distinct from'*|*'left '*'is null'*|*'left '*'coalesce('*) ;;
                    *) exit 1 ;;
                esac
                echo count >> order
                printf '%s\n' "${SESSION_COUNT-0}"
                [ "${FAIL:-}" != count ] ;;
            *) exit 1 ;;
        esac ;;
    start)
        if [ "$2" = -a ]; then echo setup >> order; exit 0; fi
        echo "$2" >> order
        touch "$2"
        [ "$2" != "${FAIL:-}" ] ;;
    run)
        [ "$SYSLOG_HOST" = logs ]
        case "$*" in
            *"--network internal"*"ZBX_ENTRY_CLOSED=1"*":/admin_password:ro"*"sha256:setup"*"--password-file /admin_password lockdown "*) ;;
            *) exit 1 ;;
        esac
        while [ "$1" != lockdown ]; do shift; done
        echo "$2" >> order
        if [ "$2" = clean ] && [ -n "${SIGNAL:-}" ]; then kill -"$SIGNAL" "$PPID"; fi
        if [ "$2" = "${FAIL:-}" ]; then exit 1; fi
        if [ "$2" = "${WARN:-}" ]; then exit 4; fi ;;
    *) exit 1 ;;
esac
SH
    chmod +x docker
}

teardown() {
    cd /
    rm -rf "${ZABBIX_DIR:?}"
}

closed() {
    [ "$status" -ne 0 ]
    [[ "$output" == *停在*重跑*手動*'start inner outer'* ]]
    [ ! -e inner ] && [ ! -e outer ] && [ ! -d .zabbix-lockdown.lock ]
}

@test "入口反序啟動，依序執行三階段與兩次 setup" {
    run sh "$script" cat <<<cat
    [ "$status" -eq 0 ]
    [ "$(paste -sd ' ' order)" = "stop prepare setup clean delete setup verify count inner outer" ]
    [[ "$output" == *關閉*秒* ]]
    run grep Example-secret calls
    [ "$status" -eq 1 ]
}

@test "關閉入口前告知所有人都會被登出，要重新登入" {
    run sh "$script" cat <<<other
    [ "$status" -ne 0 ]
    [[ "$output" == *所有人都會被登出，要重新登入*請輸入帳號* ]]
    [ ! -e order ]
}

@test "指定的資料庫容器不存在時不關入口也不做改動" {
    run env DB=test-db MISSING=test-db sh "$script" --yes cat
    [ "$status" -ne 0 ]
    [[ "$output" == *"停在 預查"* ]]
    [ ! -e order ]
    [ -f inner ] && [ -f outer ]
}

@test "資料庫容器沒有執行時不關入口也不做改動" {
    rm zabbix-db
    run sh "$script" --yes cat
    [ "$status" -ne 0 ]
    [[ "$output" == *"停在 預查"* ]]
    [ ! -e order ]
    [ -f inner ] && [ -f outer ]
}

session_failure() {
    local step="$1" expected="$2"
    shift 2
    export DB=test-db EXPECTED_DB=test-db
    run env "$@" sh "$script" --yes cat
    closed
    [[ "$output" == *"停在 $step"* ]]
    [ "$(paste -sd ' ' order)" = "$expected stop" ]
    : > order
    run sh "$script" --yes cat
    [ "$status" -eq 0 ]
    [ "$(paste -sd ' ' order)" = "stop prepare setup clean delete setup verify count inner outer" ]
    [ -f inner ] && [ -f outer ]
}

@test "清除工作階段失敗時保持入口關閉，排除後可重跑" {
    session_failure 清除工作階段 "stop prepare setup clean delete" FAIL=delete
}

@test "確認工作階段查詢失敗時即使輸出零也保持入口關閉，排除後可重跑" {
    session_failure 確認工作階段 "stop prepare setup clean delete setup verify count" FAIL=count
}

@test "確認工作階段結果非零時保持入口關閉，排除後可重跑" {
    session_failure 確認工作階段 "stop prepare setup clean delete setup verify count" SESSION_COUNT=1
}

@test "確認工作階段結果空白時保持入口關閉，排除後可重跑" {
    session_failure 確認工作階段 "stop prepare setup clean delete setup verify count" SESSION_COUNT=
}

@test "帳號、輸入、容器、檔案預查不符時不關入口" {
    run sh "$script" --yes '-bad'
    [ "$status" -ne 0 ]
    run sh "$script" cat <<<other
    [ "$status" -ne 0 ]
    run env MISSING=inner sh "$script" --yes cat
    [ "$status" -ne 0 ]
    rm secrets/admin_password
    run sh "$script" --yes cat
    [ "$status" -ne 0 ]
    [ ! -e order ]
}

@test "入口仍在執行則不開始 prepare" {
    run env STUCK=1 sh "$script" --yes cat
    [ "$status" -ne 0 ]
    run grep prepare order
    [ "$status" -eq 1 ]
}

@test "任一階段或重啟失敗都關閉入口，可從頭重跑" {
    for fail in prepare clean verify inner outer; do
        run env FAIL="$fail" sh "$script" --yes cat
        closed
        run sh "$script" --yes cat
        [ "$status" -eq 0 ]
        [ -f outer ] && [ -f inner ]
    done
}

@test "setup 非零或健康檢查逾時保持關閉" {
    run env CODE=4 sh "$script" --yes cat
    closed
    run env HEALTH=starting sh "$script" --yes cat
    closed
}

@test "中斷會釋放鎖並保持入口關閉" {
    for signal in INT TERM HUP; do
        run env SIGNAL="$signal" sh "$script" --yes cat
        closed
    done
}

@test "執行中不接手，程序結束後可重跑" {
    mkdir .zabbix-lockdown.lock
    echo "$$" > .zabbix-lockdown.lock/pid
    run sh "$script" --yes cat
    [ "$status" -ne 0 ]
    [ ! -e order ]
    echo 99999999 > .zabbix-lockdown.lock/pid
    run sh "$script" --yes cat
    [ "$status" -eq 0 ]
    mkdir .zabbix-lockdown.lock
    run sh "$script" --yes cat
    [ "$status" -eq 0 ]
    [ ! -d .zabbix-lockdown.lock ]
}

@test "syslog 未送達仍完成開啟並回傳 4" {
    run env WARN=prepare sh "$script" --yes cat
    [ "$status" -eq 4 ]
    [[ "$output" == *syslog* ]]
    [ -f inner ] && [ -f outer ]
}
