#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"
    export S PATH="$S/bin:$PATH"
    deploy="$BATS_TEST_DIRNAME/../deploy.sh"
    cron="$S/etc/config/crontab"
    target="$S/install"
    outage="$S/outage"
    mkdir -p "$S/bin" "$S/etc/config" "$S/share/nas-backup"
    echo '0 3 * * * /bin/true' > "$cron"
    cp "$cron" "$S/original"
    echo '  dummy admin password  ' > "$S/pw"
    echo dummy > "$S/router-password"
    chmod 600 "$S/pw" "$S/router-password"
    cat > "$S/conf" <<EOF
INSTALL_DIR=$target
OUTAGE_DIR=$outage
ROUTER_PASSWORD_FILE=$S/router-password
ROUTER_URL=https://192.0.2.1
ROUTER_USER=admin
PING_TARGETS="192.0.2.3 192.0.2.4"
SYSLOG_HOST=192.0.2.2
EOF
    cat > "$S/bin/ssh" <<'EOF'
#!/bin/bash
set -eu
remote=${!#}
[[ $remote == 'bash -s -- '* ]] || exit 1
read -ra args <<< "${remote#bash -s -- }"
sed "
    s@/etc/config@$S/etc/config@g
    s@/share/nas-backup@$S/share/nas-backup@g
    s@/usr/bin/crontab@$S/bin/crontab@g
" > "$S/stdin"
exec bash -s -- "${args[@]}" < "$S/stdin"
EOF
    cat > "$S/bin/sudo" <<'EOF'
#!/bin/bash
set -eu
echo "$*" >> "$S/sudo.log"
[[ $1 != -k ]] || exit 0
[[ $1 == -S && $2 == -p && $3 == '' ]] || exit 2
shift 3
IFS= read -r password
[[ $password == "$(<"$S/pw")" ]] || exit 1
exec "$@"
EOF
    cat > "$S/bin/crontab" <<'EOF'
#!/bin/bash
cp "$1" "$S/loaded"
EOF
    chmod +x "$S"/bin/*
}

teardown() { rm -rf "$S"; }

deploy_action() {
    local action=$1
    shift
    if [ "$action" != check ]; then
        set -- --password-file "$S/pw" "$@"
    fi
    run bash "$deploy" "$action" --nas nas --conf "$S/conf" "$@"
    echo "$output"
    [ -f "$deploy" ]
}

@test "重複安裝保留原排程，監控排程只有一行且腳本與設定內容一致" {
    for _ in 1 2; do
        deploy_action install
        [ "$status" -eq 0 ]
        cmp "$BATS_TEST_DIRNAME/../sim-watchdog.sh" "$target/sim-watchdog.sh"
        cmp "$S/conf" "$target/sim-watchdog.conf"
        [ -d "$target/state" ]
        [ -d "$outage" ]
        grep -Fxf "$S/original" "$cron"
        [ "$(grep -c '#nas_setup-sim-watchdog$' "$cron")" -eq 1 ]
        grep -Fx "* * * * * /bin/bash $target/sim-watchdog.sh run >/dev/null 2>&1 #nas_setup-sim-watchdog" "$cron"
        cmp "$cron" "$S/loaded"
    done
}

@test "缺少路由器密碼檔時安裝失敗，排程不變" {
    rm "$S/router-password"
    deploy_action install
    [ "$status" -ne 0 ]
    [ -f "$S/stdin" ]
    cmp "$S/original" "$cron"
    [ ! -e "$S/loaded" ]
    [ ! -e "$target" ]
}

@test "必要欄位空白時安裝失敗，排程不變" {
    cp "$S/conf" "$S/conf.orig"
    for key in PING_TARGETS SYSLOG_HOST ROUTER_URL ROUTER_USER; do
        for value in '' '""'; do
            grep -v "^$key=" "$S/conf.orig" > "$S/conf"
            echo "$key=$value" >> "$S/conf"
            deploy_action install
            [ "$status" -ne 0 ]
            [[ $output == *"$key"* ]]
            [ ! -e "$S/stdin" ]
            cmp "$S/original" "$cron"
            [ ! -e "$target" ]
        done
    done
}

@test "必要欄位載入後為空白時安裝失敗（行尾註解、重複定義），排程不變" {
    cp "$S/conf" "$S/conf.orig"
    for key in PING_TARGETS SYSLOG_HOST ROUTER_URL ROUTER_USER; do
        for scenario in inline_comment duplicate; do
            if [ "$scenario" = inline_comment ]; then
                grep -v "^$key=" "$S/conf.orig" > "$S/conf"
                echo "$key=\"\" # off" >> "$S/conf"
            else
                cp "$S/conf.orig" "$S/conf"
                echo "$key=" >> "$S/conf"
            fi
            deploy_action install
            [ "$status" -ne 0 ]
            [[ $output == *"$key"* ]]
            [ ! -e "$S/stdin" ]
            cmp "$S/original" "$cron"
            [ ! -e "$target" ]
        done
    done
}

@test "移除排程及安裝目錄，保留斷線存證" {
    deploy_action install
    [ "$status" -eq 0 ]
    grep -F '#nas_setup-sim-watchdog' "$cron"
    echo 'locked=1' > "$target/state/state"
    mkdir "$outage/20260101-000000"
    echo '{}' > "$outage/20260101-000000/status.json"
    deploy_action remove
    [ "$status" -eq 0 ]
    cmp "$S/original" "$cron"
    cmp "$cron" "$S/loaded"
    [ ! -e "$target" ]
    grep -Fx '{}' "$outage/20260101-000000/status.json"
}

@test "已安裝且狀態新鮮時檢查成功，不使用 sudo" {
    deploy_action install
    [ "$status" -eq 0 ]
    printf 'last_tick=%s\ndown_since=\nlocked=0\n' "$(date +%s)" > "$target/state/state"
    rm -f "$S/sudo.log"
    deploy_action check
    [ "$status" -eq 0 ]
    [[ $output == *locked=0* ]]
    [ ! -e "$S/sudo.log" ]
}

@test "尚未安裝時檢查失敗" {
    deploy_action check
    [ "$status" -eq 1 ]
    [[ $output == *NG* ]]
    [ ! -e "$S/sudo.log" ]
}
