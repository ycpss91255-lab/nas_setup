#!/usr/bin/env bats

LINKS="/opt/wifi:opt-wifi /etc/freeradius:etc-freeradius /run/wifi-radius:run-wifi-radius"

setup() {
    [ -f "${RADIUS_TEST_DOCKERENV:-/.dockerenv}" ] || skip "只在測試容器裡跑"
    local link
    for link in $LINKS; do
        [ ! -e "${link%%:*}" ] && [ ! -L "${link%%:*}" ] || skip "${link%%:*} 已經存在，不動它"
    done
    T="$(mktemp -d)"
    export T
    mkdir -p "$T/bin"
    for link in $LINKS; do
        mkdir -p "$T/root/${link#*:}"
        ln -s "$T/root/${link#*:}" "${link%%:*}"
    done
    mkdir -p /etc/freeradius/sites-enabled /etc/freeradius/mods-enabled /etc/freeradius/policy.d
    cp -r /repo/radius/conf/. /opt/wifi/
    mkdir /opt/wifi/certs /opt/wifi/secrets
    for f in ca.pem server.pem server.key ldap-ca.pem; do echo test > "/opt/wifi/certs/$f"; done
    printf 'reader-pw\n' > /opt/wifi/secrets/ldap_bind_pw
    printf 'shared-secret\n' > /opt/wifi/secrets/radius_secret
    printf 'MAC,名稱,使用者,類別\n' > /opt/wifi/wifi-macs.csv
    echo 'auth = no' > /etc/freeradius/radiusd.conf
    [ -e /usr/share/zoneinfo/Asia/Taipei ] || { mkdir -p /usr/share/zoneinfo/Asia && touch /usr/share/zoneinfo/Asia/Taipei; }
    getent group freerad >/dev/null || groupadd freerad
    printf '#!/bin/sh\nexport -p > "$T/env"\n' > "$T/bin/freeradius"
    printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$T/sent"\n' > "$T/bin/logger"
    chmod +x "$T/bin/freeradius" "$T/bin/logger"
    PATH="$T/bin:$PATH"
    export WIFI_LOG_STATE="$T/state" WIFI_LOG_NOW=1000000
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

env_of() { sed -n "s/^      $1: \"\(.*\)\"\$/\1/p" /repo/radius/compose.yaml; }
default_of() { sed -n "s/^$1=\"\\\${$1:-\(.*\)}\"\$/\1/p" /repo/radius/conf/start.sh; }
version_of() { printf '%s\n' "$1" | sed -n 's|^freeradius/freeradius-server:\([^@]*\).*|\1|p'; }

start_with_compose_env() {
    local line
    while IFS= read -r line; do
        export "$line"
    done < <(sed -n 's/^      \([A-Z_]*\): "\(.*\)"$/\1=\2/p' /repo/radius/compose.yaml)
    for line in CLIENT_IP=192.0.2.1 SYSLOG_HOST=192.0.2.2 "$@"; do
        export "$line"
    done
    sh /opt/wifi/start.sh
}

module() {
    local prog
    prog="$(sed -n 's/^[[:space:]]*program = "\(.*\)"$/\1/p' /etc/freeradius/mods-enabled/wifi_syslog \
        | sed -e 's/\\"/"/g' -e 's/%{Tmp-String-0}/fail/' -e 's/%{Tmp-String-2}/member/' \
            -e 's/%{client:shortname}/wifi_ap/' -e "s/%{Tmp-String-3}/$1/" -e 's/\$ENV{\([A-Z_]*\)}/${\1}/g')"
    (. "$T/env" && eval "$prog")
}

alerts() { grep -c -- '--priority authpriv.err' "$T/sent" 2>/dev/null || true; }

@test "FreeRADIUS 用 3.2.11 以上(修正 EAP-TTLS 漏洞),compose 和 make-certs.sh 同一個版本" {
    compose="$(version_of "$(sed -n 's/^    image: //p' /repo/radius/compose.yaml)")"
    certs="$(version_of "$(sed -n 's/^IMAGE="\(.*\)"$/\1/p' /repo/radius/make-certs.sh)")"
    echo "compose=$compose make-certs=$certs"
    [[ "$compose" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
    [ "$compose" = "$certs" ]
    [ "$(printf '3.2.11\n%s\n' "$compose" | sort -V | head -1)" = 3.2.11 ]
}

@test "compose 寫出連續失敗通知的次數和分鐘數，值和 start.sh 的預設一致" {
    for v in WIFI_FAIL_LIMIT WIFI_FAIL_WINDOW; do
        echo "$v compose=$(env_of "$v") start.sh=$(default_of "$v")"
        [ -n "$(env_of "$v")" ]
        [ "$(env_of "$v")" = "$(default_of "$v")" ]
    done
}

@test "compose 的次數和分鐘數經 start.sh、wifi_syslog 交給 wifi-log.sh 使用" {
    limit="$(env_of WIFI_FAIL_LIMIT)"
    window="$(env_of WIFI_FAIL_WINDOW)"
    [ -n "$limit" ]
    [ -n "$window" ]
    start_with_compose_env
    grep -qxF "export WIFI_FAIL_LIMIT='$limit'" "$T/env"
    grep -qxF "export WIFI_FAIL_WINDOW='$window'" "$T/env"
    for i in $(seq "$limit"); do module "02-00-00-00-01-$(printf %02d "$i")"; done
    [ "$(alerts)" = 0 ]
    module 02-00-00-00-02-00
    [ "$(alerts)" = 1 ]
    grep -qF -- "--priority authpriv.err -- Wi-Fi login failures: account member failed $((limit + 1)) times in $window min (AP wifi_ap, device 02-00-00-00-02-00)." "$T/sent"
}

@test "次數和分鐘數換成和預設不同的值，也經 start.sh、wifi_syslog 交給 wifi-log.sh 使用" {
    start_with_compose_env WIFI_FAIL_LIMIT=2 WIFI_FAIL_WINDOW=3
    grep -qxF "export WIFI_FAIL_LIMIT='2'" "$T/env"
    grep -qxF "export WIFI_FAIL_WINDOW='3'" "$T/env"
    module 02-00-00-00-03-01
    module 02-00-00-00-03-02
    [ "$(alerts)" = 0 ]
    module 02-00-00-00-03-03
    [ "$(alerts)" = 1 ]
    grep -qF -- "--priority authpriv.err -- Wi-Fi login failures: account member failed 3 times in 3 min (AP wifi_ap, device 02-00-00-00-03-03)." "$T/sent"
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
