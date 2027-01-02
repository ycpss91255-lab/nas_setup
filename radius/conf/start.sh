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
syslog_local() {
    echo "SYSLOG_HOST 不能是本機位址($SYSLOG_HOST):QNAP 的 Syslog 伺服器會丟掉 127.0.0.1 送來的紀錄，請填 NAS 的區網 IP" >&2
    exit 1
}
case "$(printf %s "$SYSLOG_HOST" | tr '[:upper:]' '[:lower:]')" in
    127.* | localhost | localhost.* | localhost6 | localhost6.* | ip6-localhost | ip6-loopback | ::1 | 0:0:0:0:0:0:0:1 | 0.0.0.0 | :: | ::ffff:127.*) syslog_local ;;
esac
SYSLOG_PORT="${SYSLOG_PORT:-514}"
case "$SYSLOG_HOST" in
    -* | *[!A-Za-z0-9.:-]*) echo "SYSLOG_HOST 只能有英數字、點、冒號、減號:$SYSLOG_HOST" >&2; exit 1 ;;
esac
for addr in $({ getent -A ahosts "$SYSLOG_HOST" 2>/dev/null || getent ahosts "$SYSLOG_HOST"; } | awk '{print $1}'); do
    case "$addr" in
        127.* | ::1 | 0.0.0.0 | :: | ::ffff:127.* | ::ffff:0.0.0.0) syslog_local ;;
    esac
done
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

[ -f "$C/wifi-macs.csv" ] || { echo "缺少白名單 wifi-macs.csv(沒有裝置也要建立表頭)" >&2; exit 1; }
WIFI_MAC_MODE=enforce
mode_file="$C/wifi-mode.conf"
if [ -e "$mode_file" ] || [ -L "$mode_file" ]; then
    [ -f "$mode_file" ] && WIFI_MAC_MODE="$(awk '
        { sub(/\r$/, "") }
        NR == 1 && /^WIFI_MAC_MODE=(report|enforce)$/ { split($0, a, "="); mode=a[2] }
        END { if (NR != 1 || !mode) exit 1; print mode }
    ' "$mode_file")" || { echo "wifi-mode.conf 只能寫一行 WIFI_MAC_MODE=report 或 WIFI_MAC_MODE=enforce" >&2; exit 1; }
fi
mkdir -p "$R"/mods-config/files
MACS="$R/mods-config/files/wifi_macs"
rm -f "$R/mods-config/files/wifi_mac_users"
LC_ALL=C awk -v bom="$BOM" '
function fail(msg) {
    print "白名單 wifi-macs.csv 第 " first " 行:" msg > "/dev/stderr"
    failed=1
    exit 1
}
function record(    m,n,i,out) {
    if (col != 4) fail("需要 4 欄")
    if (first == 1) {
        if (a[1] != "MAC" || a[2] != "名稱" || a[3] != "使用者" || a[4] != "類別") fail("表頭不正確")
        return
    }
    m=toupper(a[1])
    n=split(m,parts,/[:-]/)
    if (n == 1) { n=split(m,parts,/[.]/); if (n != 3) fail("MAC 不合法") }
    else if (n != 6) fail("MAC 不合法")
    for (i=1;i<=n;i++)
        if (length(parts[i]) != 12/n || parts[i] ~ /[^A-F0-9]/) fail("MAC 不合法")
    if (a[3] != "" && a[3] !~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/) fail("使用者不合法")
    gsub(/[:.-]/,"",m)
    for (i=1;i<=12;i+=2) out=out (i==1 ? "" : "-") substr(m,i,2)
    if (seen[out]++) fail("MAC " out " 重複")
    print out
}
BEGIN { first=1 }
{
    if (NR == 1 && index($0,bom)==1) $0=substr($0,length(bom)+1)
    sub(/\r$/, "")
    if (!quoted) { first=NR; col=1; a[col]=""; closed=0 }
    for (i=1;i<=length($0);i++) {
        c=substr($0,i,1)
        if (quoted) {
            if (c != "\"") a[col]=a[col] c
            else if (substr($0,i+1,1)=="\"") { a[col]=a[col] c; i++ }
            else { quoted=0; closed=1 }
        } else if (c==",") {
            a[++col]=""
            closed=0
        } else if (closed || c=="\r") fail("欄位格式不合法")
        else if (c=="\"") {
            if (a[col]!="") fail("引號位置不合法")
            quoted=1
        } else a[col]=a[col] c
    }
    if (quoted) a[col]=a[col] "\n"
    else record()
}
END {
    if (!failed && !NR) fail("缺少表頭")
    if (!failed && quoted) fail("引號未結束")
}
' "$C/wifi-macs.csv" > "$MACS.new"
mv -f "$MACS.new" "$MACS"
chown root:freerad "$MACS"
chmod 640 "$MACS"
[ -s "$MACS" ] || echo "注意：白名單沒有任何裝置(模式 $WIFI_MAC_MODE)"
export WIFI_MAC_MODE

rm -f "$R"/sites-enabled/* "$R"/mods-enabled/eap "$R"/mods-enabled/wifi_macs
cp "$C"/sites/default "$C"/sites/inner-tunnel "$R"/sites-enabled/
cp "$C"/mods/ldap "$C"/mods/eap "$C"/mods/wifi_syslog "$C"/mods/wifi_macs "$R"/mods-enabled/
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
