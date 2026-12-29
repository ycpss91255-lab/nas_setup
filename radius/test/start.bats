#!/usr/bin/env bats

LINKS="/opt/wifi:opt-wifi /etc/freeradius:etc-freeradius"

setup() {
    [ -f "${RADIUS_TEST_DOCKERENV:-/.dockerenv}" ] || skip "只在測試容器裡跑"
    local link
    for link in $LINKS; do
        [ ! -e "${link%%:*}" ] && [ ! -L "${link%%:*}" ] || skip "${link%%:*} 已經存在，不動它"
    done
    T="$(mktemp -d)"
    export T
    for link in $LINKS; do
        mkdir -p "$T/root/${link#*:}"
        ln -s "$T/root/${link#*:}" "${link%%:*}"
    done
    export LDAP_HOST=192.0.2.2 LDAP_BASE_DN=dc=example,dc=com LDAP_BIND_USER=reader WIFI_GROUP=wifi CLIENT_IP=192.0.2.1 SYSLOG_HOST=192.0.2.3
    mkdir -p /etc/freeradius/sites-enabled /etc/freeradius/mods-enabled /etc/freeradius/policy.d "$T/bin"
    cp -r /repo/radius/conf/. /opt/wifi/
    mkdir /opt/wifi/certs /opt/wifi/secrets
    for f in ca.pem server.pem server.key ldap-ca.pem; do echo test > "/opt/wifi/certs/$f"; done
    printf 'reader-pw\n' > /opt/wifi/secrets/ldap_bind_pw
    printf 'shared-secret\n' > /opt/wifi/secrets/radius_secret
    printf 'mode enforce\n02-00-00-00-00-01 a\n' > /opt/wifi/wifi-macs.txt
    echo 'auth = no' > /etc/freeradius/radiusd.conf
    mkdir -p /usr/share/zoneinfo/Asia /usr/share/zoneinfo/Europe
    touch /usr/share/zoneinfo/Asia/Taipei /usr/share/zoneinfo/Europe/Paris
    getent group freerad >/dev/null || groupadd freerad
    printf '#!/bin/sh\nprintf %%s "$LDAP_BIND_PW" > "$T/ldap_bind_pw"\nprintf %%s "$RADIUS_SECRET" > "$T/radius_secret"\nprintf %%s "$SYSLOG_HOST:$SYSLOG_PORT" > "$T/syslog"\nprintf %%s "$WIFI_FAIL_LIMIT:$WIFI_FAIL_WINDOW:$WIFI_ALERT_MAX" > "$T/fail"\nprintf %%s "$WIFI_MAC_MODE" > "$T/macmode"\n' > "$T/bin/freeradius"
    chmod +x "$T/bin/freeradius"
    PATH="$T/bin:$PATH"
    SETUP_DONE=1
}

teardown() {
    [ "${SETUP_DONE:-}" = 1 ] || return 0
    case "${T:-}" in
        /tmp/tmp.*) ;;
        *) return 0 ;;
    esac
    local link
    for link in $LINKS; do
        [ ! -L "${link%%:*}" ] || [ "$(readlink "${link%%:*}")" != "$T/root/${link#*:}" ] || rm -f "${link%%:*}"
    done
    rm -rf "$T"
}

start() { sh /opt/wifi/start.sh; }

@test "密碼檔結尾的換行不算密碼" {
    printf 'shared-secret\r\n' > /opt/wifi/secrets/radius_secret
    start
    [ "$(cat "$T/radius_secret")" = shared-secret ]
    [ "$(cat "$T/ldap_bind_pw")" = reader-pw ]
}

@test "密碼前後的空白保留" {
    printf ' shared secret \n' > /opt/wifi/secrets/radius_secret
    start
    [ "$(cat "$T/radius_secret"; echo .)" = ' shared secret .' ]
}

@test "密碼檔開頭的 UTF-8 BOM 不算密碼" {
    printf '\357\273\277shared-secret\r\n' > /opt/wifi/secrets/radius_secret
    printf '\357\273\277reader-pw\r\n' > /opt/wifi/secrets/ldap_bind_pw
    start
    [ "$(cat "$T/radius_secret")" = shared-secret ]
    [ "$(cat "$T/ldap_bind_pw")" = reader-pw ]
}

@test "密碼檔沒有內容時停止，並說明是哪個檔" {
    for f in ldap_bind_pw radius_secret; do
        cp "/opt/wifi/secrets/$f" "$T/backup"
        for content in '' '\n' '\r\n\r\n' '\357\273\277' '\357\273\277\r\n'; do
            printf "$content" > "/opt/wifi/secrets/$f"
            run start
            [ "$status" -ne 0 ]
            [[ "$output" == *"secrets/$f"* ]]
            [ ! -e "$T/radius_secret" ]
        done
        cp "$T/backup" "/opt/wifi/secrets/$f"
    done
}

@test "沒有密碼檔時停止，並說明是哪個檔" {
    for f in ldap_bind_pw radius_secret; do
        mv "/opt/wifi/secrets/$f" "$T/backup"
        run start
        [ "$status" -ne 0 ]
        [[ "$output" == *"secrets/$f"* ]]
        [ ! -e "$T/radius_secret" ]
        mv "$T/backup" "/opt/wifi/secrets/$f"
    done
}

@test "沒有指定 syslog 位址時停止，並說明要填 NAS 的區網 IP" {
    for host in unset ''; do
        if [ "$host" = unset ]; then unset SYSLOG_HOST; else SYSLOG_HOST="$host"; fi
        run start
        [ "$status" -ne 0 ]
        [[ "$output" == *SYSLOG_HOST* ]]
        [[ "$output" == *區網\ IP* ]]
        [ ! -e "$T/syslog" ]
    done
}

@test "syslog 位址是本機(loopback)時停止，QNAP 會丟掉這些紀錄" {
    for host in 127.0.0.1 127.1.2.3 localhost LocalHost ::1 0:0:0:0:0:0:0:1 0.0.0.0 ::; do
        SYSLOG_HOST="$host" run start
        [ "$status" -ne 0 ]
        [[ "$output" == *SYSLOG_HOST* ]]
        [[ "$output" == *127.0.0.1* ]]
        [[ "$output" == *區網\ IP* ]]
        [ ! -e "$T/syslog" ]
    done
}

@test "沒有指定 syslog 埠時用 514" {
    unset SYSLOG_PORT
    start
    [ "$(cat "$T/syslog")" = 192.0.2.3:514 ]
}

@test "可以指定 syslog 的位址和埠" {
    SYSLOG_HOST=192.0.2.9 SYSLOG_PORT=1514 start
    [ "$(cat "$T/syslog")" = 192.0.2.9:1514 ]
}

@test "syslog 位址含空白、引號或其他字元時停止" {
    for host in '192.0.2.9 --udp' '192.0.2.9"' 'a;b' '-x'; do
        SYSLOG_HOST="$host" run start
        [ "$status" -ne 0 ]
        [[ "$output" == *SYSLOG_HOST* ]]
        [ ! -e "$T/syslog" ]
    done
}

@test "syslog 埠不是 1-65535 的數字時停止" {
    for port in 0 65536 abc '514 ' 0514; do
        SYSLOG_PORT="$port" run start
        [ "$status" -ne 0 ]
        [[ "$output" == *SYSLOG_PORT* ]]
        [ ! -e "$T/syslog" ]
    done
}

@test "沒有指定時，連續失敗超過 5 次、10 分鐘內就通知" {
    unset WIFI_FAIL_LIMIT WIFI_FAIL_WINDOW WIFI_ALERT_MAX
    start
    [ "$(cat "$T/fail")" = 5:10:3 ]
}

@test "可以指定連續失敗的次數和分鐘數" {
    WIFI_FAIL_LIMIT=3 WIFI_FAIL_WINDOW=30 WIFI_ALERT_MAX=7 start
    [ "$(cat "$T/fail")" = 3:30:7 ]
}

@test "連續失敗的次數或分鐘數不是正整數時停止" {
    for v in 0 abc -1 '5 ' 05 100001; do
        WIFI_FAIL_LIMIT="$v" run start
        [ "$status" -ne 0 ]
        [[ "$output" == *WIFI_FAIL_LIMIT* ]]
        WIFI_FAIL_WINDOW="$v" run start
        [ "$status" -ne 0 ]
        [[ "$output" == *WIFI_FAIL_WINDOW* ]]
        WIFI_ALERT_MAX="$v" run start
        [ "$status" -ne 0 ]
        [[ "$output" == *WIFI_ALERT_MAX* ]]
        [ ! -e "$T/fail" ]
    done
}

@test "沒有指定時區時用 Asia/Taipei,紀錄時間和 NAS 一致" {
    unset TZ
    start
    [ "$(readlink /etc/localtime)" = /usr/share/zoneinfo/Asia/Taipei ]
}

@test "可以指定時區" {
    TZ=Europe/Paris start
    [ "$(readlink /etc/localtime)" = /usr/share/zoneinfo/Europe/Paris ]
}

@test "時區不存在或含奇怪的字元時停止" {
    for tz in Nope/Zone ../../etc/passwd /etc/passwd 'Asia/Taipei x' 'Asia/Taipei;x'; do
        TZ="$tz" run start
        [ "$status" -ne 0 ]
        [[ "$output" == *TZ* ]]
    done
}

@test "啟動時清掉上次留下的計數" {
    mkdir -p /run/wifi-radius
    touch /run/wifi-radius/a-old /run/wifi-radius/lock
    start
    [ -z "$(ls -A /run/wifi-radius)" ]
    [ "$(stat -c '%U:%G %a' /run/wifi-radius)" = 'root:freerad 770' ]
}

@test "沒有 LDAP 的 CA(certs/ldap-ca.pem)時停止" {
    rm /opt/wifi/certs/ldap-ca.pem
    run start
    [ "$status" -ne 0 ]
    [[ "$output" == *certs/ldap-ca.pem* ]]
    [ ! -e "$T/radius_secret" ]
}

@test "LDAP 的 CA 複製到 freerad 讀得到的位置" {
    printf 'ldap-ca\n' > /opt/wifi/certs/ldap-ca.pem
    start
    [ "$(cat /etc/freeradius/certs/ldap/ca.pem)" = ldap-ca ]
    [ "$(stat -c '%U:%G %a' /etc/freeradius/certs/ldap/ca.pem)" = "root:freerad 640" ]
    [ "$(stat -c '%U:%G %a' /etc/freeradius/certs/ldap)" = "root:freerad 750" ]
}

@test "setup 跳過時,teardown 不動真實位置的檔案" {
    teardown
    unset SETUP_DONE
    for p in /opt/wifi /etc/freeradius /run/wifi-radius; do
        mkdir -p "$p"
        echo keep > "$p/sentinel"
    done
    outside="$(unset SETUP_DONE T; RADIUS_TEST_DOCKERENV=/nonexistent; skip() { echo "skip: $*"; exit 0; }; setup)" || true
    (unset SETUP_DONE T; teardown) || true
    existing="$(unset SETUP_DONE T; skip() { echo "skip: $*"; exit 0; }; setup)" || true
    (unset SETUP_DONE T; teardown) || true
    echo "$outside / $existing"
    [ "$outside" = "skip: 只在測試容器裡跑" ]
    [ "$existing" = "skip: /opt/wifi 已經存在，不動它" ]
    for p in /opt/wifi /etc/freeradius /run/wifi-radius; do
        echo "$p: $(ls -A "$p" 2>&1 | tr '\n' ' ')"
        [ "$(cat "$p/sentinel")" = keep ]
        [ "$(ls -A "$p")" = sentinel ]
    done
    rm -rf /opt/wifi /etc/freeradius /run/wifi-radius
}

macs_out() { cat /etc/freeradius/mods-config/files/wifi_macs; }

@test "白名單換成 FreeRADIUS 的格式，MAC 統一成大寫加減號" {
    printf '# 註解\r\n\nmode report\n02:00:00:00:00:0a 筆電\naabb.ccdd.ee0b\n' > /opt/wifi/wifi-macs.txt
    start
    [ "$(macs_out)" = "$(printf '02-00-00-00-00-0A\nAA-BB-CC-DD-EE-0B')" ]
    [ "$(cat "$T/macmode")" = report ]
}

@test "沒寫 mode 時是 enforce" {
    printf '02-00-00-00-00-01 a\n' > /opt/wifi/wifi-macs.txt
    start
    [ "$(cat "$T/macmode")" = enforce ]
}

@test "沒有白名單檔時停止" {
    rm /opt/wifi/wifi-macs.txt
    run start
    [ "$status" -ne 0 ]
    [[ "$output" == *"wifi-macs.txt"* ]]
}

@test "白名單有不合法的行時停止，並說明是哪一行" {
    for bad in 'DEFAULT' '02-00-00-00-00' 'mode off' '02-00-00-00-00-01 Auth-Type := Accept'; do
        printf '02-00-00-00-00-01 a\n%s\n' "$bad" > /opt/wifi/wifi-macs.txt
        run start
        [ "$status" -ne 0 ]
        [[ "$output" == *"第 2 行"* ]]
    done
}

@test "只看 MAC:使用者和類別只是紀錄，不產生帳號綁定" {
    printf '02:00:00:00:00:0a 筆電 member\n02-00-00-00-00-0B host\n02-00-00-00-00-0C\tws-a 工作站 內建 Wi-Fi\tusera\t個人裝置\n02-00-00-00-00-0D\t-\t-\t-\n' > /opt/wifi/wifi-macs.txt
    start
    [ "$(macs_out)" = "$(printf '02-00-00-00-00-0A\n02-00-00-00-00-0B\n02-00-00-00-00-0C\n02-00-00-00-00-0D')" ]
    [ ! -e /etc/freeradius/mods-config/files/wifi_mac_users ]
    ! grep -q wifi_mac_user /etc/freeradius/sites-enabled/inner-tunnel /etc/freeradius/policy.d/wifi /etc/freeradius/mods-enabled/wifi_macs
}

@test "用 tab 分隔的行最多 4 欄，MAC 不合法或欄位太多時停止" {
    for bad in "$(printf '02-00-00-00-00-0Z\ta')" "$(printf '02-00-00-00-00-01\ta\tb\tc\td')" "$(printf 'DEFAULT\ta\tb')"; do
        printf '02-00-00-00-00-01 a\n%s\n' "$bad" > /opt/wifi/wifi-macs.txt
        run start
        [ "$status" -ne 0 ]
        [[ "$output" == *"第 2 行"* ]]
    done
}

@test "同一個 MAC 寫兩行時停止" {
    printf '02-00-00-00-00-01 a member\n02:00:00:00:00:01\tb\n' > /opt/wifi/wifi-macs.txt
    run start
    [ "$status" -ne 0 ]
    [[ "$output" == *"第 2 行"*"重複"* ]]
}

@test "只有空白的行和縮排的註解略過" {
    printf '02-00-00-00-00-01 a\n   \n  # 註解\n\t\n' > /opt/wifi/wifi-macs.txt
    start
    [ "$(macs_out)" = 02-00-00-00-00-01 ]
}
