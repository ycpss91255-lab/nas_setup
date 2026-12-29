#!/bin/sh
set -eu
C=/opt/wifi
R=/etc/freeradius

for v in LDAP_HOST LDAP_BASE_DN LDAP_BIND_USER WIFI_GROUP CLIENT_IP; do
    eval "val=\${$v:-}"
    [ -n "$val" ] || { echo "缺少環境變數 $v" >&2; exit 1; }
done
SYSLOG_HOST="${SYSLOG_HOST:-}"
[ -n "$SYSLOG_HOST" ] || { echo "缺少環境變數 SYSLOG_HOST:請填 NAS 的區網 IP" >&2; exit 1; }
case "$(printf %s "$SYSLOG_HOST" | tr '[:upper:]' '[:lower:]')" in
    127.* | localhost | localhost.* | ::1 | 0:0:0:0:0:0:0:1 | 0.0.0.0 | :: | ::ffff:127.*)
        echo "SYSLOG_HOST 不能是本機位址($SYSLOG_HOST):QNAP 的 Syslog 伺服器會丟掉 127.0.0.1 送來的紀錄，請填 NAS 的區網 IP" >&2; exit 1 ;;
esac
SYSLOG_PORT="${SYSLOG_PORT:-514}"
case "$SYSLOG_HOST" in
    -* | *[!A-Za-z0-9.:-]*) echo "SYSLOG_HOST 只能有英數字、點、冒號、減號:$SYSLOG_HOST" >&2; exit 1 ;;
esac
case "$SYSLOG_PORT" in
    0* | *[!0-9]*) echo "SYSLOG_PORT 要是 1-65535 的數字:$SYSLOG_PORT" >&2; exit 1 ;;
esac
[ "${#SYSLOG_PORT}" -le 5 ] && [ "$SYSLOG_PORT" -le 65535 ] || { echo "SYSLOG_PORT 要是 1-65535 的數字:$SYSLOG_PORT" >&2; exit 1; }
WIFI_FAIL_LIMIT="${WIFI_FAIL_LIMIT:-5}"
WIFI_FAIL_WINDOW="${WIFI_FAIL_WINDOW:-10}"
WIFI_ALERT_MAX="${WIFI_ALERT_MAX:-3}"
for v in WIFI_FAIL_LIMIT WIFI_FAIL_WINDOW WIFI_ALERT_MAX; do
    eval "val=\$$v"
    case "$val" in
        0* | *[!0-9]*) echo "$v 要是 1-99999 的整數:$val" >&2; exit 1 ;;
    esac
    [ "${#val}" -le 5 ] || { echo "$v 要是 1-99999 的整數:$val" >&2; exit 1; }
done
TZ="${TZ:-Asia/Taipei}"
case "$TZ" in
    /* | *..* | *[!A-Za-z0-9/_+-]*) echo "TZ 不是時區名稱(例如 Asia/Taipei):$TZ" >&2; exit 1 ;;
esac
[ -f "/usr/share/zoneinfo/$TZ" ] || { echo "TZ 沒有這個時區(例如 Asia/Taipei):$TZ" >&2; exit 1; }
ln -sf "/usr/share/zoneinfo/$TZ" /etc/localtime
export SYSLOG_HOST SYSLOG_PORT WIFI_FAIL_LIMIT WIFI_FAIL_WINDOW WIFI_ALERT_MAX TZ
for f in ca.pem server.pem server.key ldap-ca.pem; do
    [ -s "$C/certs/$f" ] || { echo "缺少憑證 certs/$f" >&2; exit 1; }
done

BOM="$(printf '\357\273\277')"
read_secret() {
    [ -e "$C/secrets/$1" ] || { echo "缺少密碼檔 secrets/$1" >&2; exit 1; }
    secret="$(tr -d '\r\n' < "$C/secrets/$1")"
    secret="${secret#"$BOM"}"
    [ -n "$secret" ] || { echo "密碼檔 secrets/$1 是空的" >&2; exit 1; }
    printf %s "$secret" | sed 's/\\/\\\\/g'
}
LDAP_BIND_PW="$(read_secret ldap_bind_pw)"
RADIUS_SECRET="$(read_secret radius_secret)"
export LDAP_BIND_PW RADIUS_SECRET

rm -f "$R"/sites-enabled/* "$R"/mods-enabled/eap
cp "$C"/sites/default "$C"/sites/inner-tunnel "$R"/sites-enabled/
cp "$C"/mods/ldap "$C"/mods/eap "$C"/mods/wifi_syslog "$R"/mods-enabled/
cp "$C"/policy/wifi "$R"/policy.d/wifi
cp "$C"/clients.conf "$R"/clients.conf

cp "$C"/wifi-log.sh "$R"/wifi-log.sh
chown root:freerad "$R"/wifi-log.sh
chmod 640 "$R"/wifi-log.sh
mkdir -p /run/wifi-radius
find /run/wifi-radius -mindepth 1 -delete
chown root:freerad /run/wifi-radius
chmod 770 /run/wifi-radius

mkdir -p "$R"/certs/wifi
cp "$C"/certs/ca.pem "$C"/certs/server.pem "$C"/certs/server.key "$R"/certs/wifi/
chown -R root:freerad "$R"/certs/wifi
chmod 750 "$R"/certs/wifi
chmod 640 "$R"/certs/wifi/*
mkdir -p "$R"/certs/ldap
cp "$C"/certs/ldap-ca.pem "$R"/certs/ldap/ca.pem
chown -R root:freerad "$R"/certs/ldap
chmod 750 "$R"/certs/ldap
chmod 640 "$R"/certs/ldap/ca.pem

sed -i 's/^\(\s*auth\s*=\s*\)no/\1yes/' "$R"/radiusd.conf

exec freeradius -f -l stdout "$@"
