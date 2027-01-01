#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"
    export S PATH="$S/bin:$PATH"
    export SW_PATH="$PATH"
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
touch "$S/stdin"
sed "
    s@/etc/config@$S/etc/config@g
    s@/share/nas-backup@$S/share/nas-backup@g
    s@/usr/bin/crontab@$S/bin/crontab@g
" | bash -s -- "${args[@]}"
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
    cat > "$S/bin/curl" <<'EOF'
#!/bin/bash
set -eu
echo "$*" >> "$S/curl.log"
case ${!#} in
    */UserLogin)
        body=$(cat)
        if [[ -f $S/input ]]; then
            encoded=$(head -n 1 "$S/input" | tr -d '\n' | base64)
            [[ $body == *"\"Input_Passwd\":\"$encoded\""* ]] || exit 1
        fi
        if [[ -f $S/reject ]]; then
            printf '{"result":"%s"}\n401' "$(<"$S/reject")"
        else
            printf '{"sessionkey":"42"}\n200'
        fi ;;
    */UserLogout?sessionkey=42)
        if [[ -e $S/race ]]; then echo existing > "$S/router-password"; fi ;;
    *) exit 1 ;;
esac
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
    run setsid -w bash "$deploy" "$action" --nas nas --conf "$S/conf" "$@"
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

@test "從零互動安裝，拒絕不安全的答案並採用範例預設值" {
    rm "$S/conf" "$S/router-password"
    cp "$deploy" "$BATS_TEST_DIRNAME/../sim-watchdog.sh" "$S/"
    sed -e "s|^INSTALL_DIR=.*|INSTALL_DIR=$target|" \
        -e "s|^ROUTER_PASSWORD_FILE=.*|ROUTER_PASSWORD_FILE=$S/vault/password|" \
        -e "s|^OUTAGE_DIR=.*|OUTAGE_DIR=$outage|" \
        "$BATS_TEST_DIRNAME/../sim-watchdog.conf.example" > "$S/sim-watchdog.conf.example"
    printf '%s\n' '/bad/../dir' '' 'https://bad/' https://192.0.02.1 'https://router:443' 'a;id' operator \
        '$(id)' '192.0.2.8 192.0.2.9' localhost 127.2.3.4 ::1 0.0.0.0 192.0.2.7 "$(<"$S/pw")" 'router secret' > "$S/answers"
    run script -E never -qec 'bash "$S/deploy.sh" install --nas nas --conf "$S/conf"' /dev/null < "$S/answers"
    [ "$status" -eq 0 ]
    [[ $output == *"$S/conf"*'check --nas nas'* ]]
    [[ $output != *'router secret'* ]]
    [ "$(stat -c %a "$S/conf")" = 600 ]
    sed -e 's|^ROUTER_URL=.*|ROUTER_URL=https://router:443|' \
        -e 's|^ROUTER_USER=.*|ROUTER_USER=operator|' \
        -e 's|^PING_TARGETS=.*|PING_TARGETS="192.0.2.8 192.0.2.9"|' \
        -e 's|^SYSLOG_HOST=.*|SYSLOG_HOST=192.0.2.7|' "$S/sim-watchdog.conf.example" | cmp - "$S/conf"
    cmp "$S/conf" "$target/sim-watchdog.conf"
    [ "$(cat "$S/vault/password")" = 'router secret' ]
    [ "$(stat -c %a "$S/vault")" = 700 ]
    [ "$(stat -c %a "$S/vault/password")" = 600 ]
    [ "$(grep -c UserLogin "$S/curl.log")" -eq 1 ]
    grep -F UserLogout "$S/curl.log"
    cmp "$cron" "$S/loaded"
}

@test "沒有終端機與設定檔時不連 NAS" {
    rm "$S/conf"
    deploy_action install
    [ "$status" -ne 0 ]
    [[ $output == *設定檔* ]]
    [ ! -e "$S/stdin" ]
}

@test "沿用既有設定與密碼檔，重跑與只改簡訊間隔不登入，改帳號才再登入" {
    stat -c %i "$S/conf" "$S/router-password" > "$S/inodes"
    cp "$S/conf" "$S/local"
    for _ in 1 2; do
        deploy_action install --router-password-file "$S/pw"
        [ "$status" -eq 0 ]
        [[ $output == *"已存在，沿用 NAS 上的密碼檔"* ]]
        stat -c %i "$S/conf" "$S/router-password" | cmp - "$S/inodes"
        cmp "$S/local" "$S/conf"
        grep -Fx dummy "$S/router-password"
    done
    echo SMS_INTERVAL=20 >> "$S/conf"
    deploy_action install
    [ "$status" -eq 0 ]
    [ "$(grep -c UserLogin "$S/curl.log")" -eq 1 ]
    sed -i 's/^ROUTER_USER=.*/ROUTER_USER=new/' "$S/conf"
    deploy_action install
    [ "$status" -eq 0 ]
    [ "$(grep -c UserLogin "$S/curl.log")" -eq 2 ]
}

@test "兩組密碼保留特殊字元且不出現在輸出或參數" {
    rm "$S/router-password"
    printf '%s\n' "  nas'\"\$\\%  " > "$S/pw"
    printf '%s\n' "  router'\"\$\\%  " ignored > "$S/input"
    chmod 400 "$S/input"
    deploy_action install --router-password-file "$S/input"
    [ "$status" -eq 0 ]
    head -n 1 "$S/input" | cmp - "$S/router-password"
    for file in "$S/pw" "$S/router-password"; do
        value=$(cat "$file")
        encoded=$(printf %s "$value" | base64)
        [[ $output != *"$value"* && $output != *"$encoded"* ]]
        ! grep -F -e "$value" -e "$encoded" "$S/sudo.log" "$S/curl.log" || false
    done
    check_cleanup
}

check_cleanup() {
    local cookies
    cookies=$(awk '/UserLogin/ {for(i=1;i<=NF;i++) if($i=="-c") print $(i+1)}' "$S/curl.log")
    [ -n "$cookies" ]
    [ ! -e "${cookies%/*}" ]
    [ ! -e "${cookies%/*/*}" ]
}

@test "帳密錯、鎖定、忙碌或其他拒絕只登入一次且不安裝" {
    rm "$S/router-password"
    for reason in 'Invalid Username or Password' 'Locked User' 'Duplicated login' unknown; do
        echo "$reason" > "$S/reject"
        : > "$S/curl.log"
        deploy_action install --router-password-file "$S/pw"
        [ "$status" -ne 0 ]
        case $reason in
            Invalid*) [[ $output == *帳密錯* ]] ;;
            Locked*) [[ $output == *鎖定* ]] ;;
            Duplicated*) [[ $output == *忙碌* ]] ;;
            unknown) [[ $output == *拒絕* ]] ;;
        esac
        [ "$(grep -c UserLogin "$S/curl.log")" -eq 1 ]
        check_cleanup
        cmp "$S/original" "$cron"
        [ ! -e "$S/loaded" ]
        [ ! -e "$target" ]
        [ ! -e "$S/router-password" ]
        [ -z "$(ls -A "$S/share/nas-backup")" ]
    done
}

@test "NAS 密碼錯只驗證一次且不問路由器密碼" {
    rm "$S/router-password"
    echo wrong > "$S/wrong"
    chmod 600 "$S/wrong"
    run setsid -w bash "$deploy" install --nas nas --conf "$S/conf" --password-file "$S/wrong"
    [ "$status" -ne 0 ]
    [[ $output != *路由器* ]]
    [ "$(grep -c '^-S ' "$S/sudo.log")" -eq 1 ]
    [ ! -e "$S/curl.log" ]
    [ ! -e "$target" ]
    cmp "$S/original" "$cron"
}

@test "登入期間出現密碼檔時停止且不覆蓋" {
    rm "$S/router-password"
    touch "$S/race"
    deploy_action install --router-password-file "$S/pw"
    [ "$status" -ne 0 ]
    grep -Fx existing "$S/router-password"
    [ ! -e "$target" ]
    cmp "$S/original" "$cron"
    [ -z "$(find "$S" -name 'router-password.*')" ]
    check_cleanup
}

@test "路由器密碼檔僅安裝可指定，權限過寬時拒絕" {
    for action in check remove; do
        deploy_action "$action" --router-password-file "$S/pw"
        [ "$status" -ne 0 ]
        [ ! -e "$S/stdin" ]
    done
    rm "$S/router-password"
    echo dummy > "$S/input"
    chmod 644 "$S/input"
    deploy_action install --router-password-file "$S/input"
    [ "$status" -ne 0 ]
    [ ! -e "$S/curl.log" ]
    [ ! -e "$target" ]
    cmp "$S/original" "$cron"
}
