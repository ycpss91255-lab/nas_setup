#!/bin/bash
set -u
export LC_ALL=C
PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin
umask 022

usage() {
    cat <<'TXT'
NAS 的 DHCP 小幫手(root 排程每分鐘執行，由 nas-dhcp-helper.sh install 安裝)。

用法:nas-dhcp-helper-root.sh [--conf 設定檔] run

從 <DIR>/requests/ 讀管理帳號放進來的請求檔(<id>.req,一行):
  add|del <名稱> <MAC> <IP>
只接受這一種格式:名稱是小寫英數字與 -(1~32 字，開頭結尾不能是 -),
MAC 是 aa:bb:cc:dd:ee:ff,IP 要在設定的網段與保留範圍內，不能是動態範圍、閘道、DNS、
保護清單裡的位址。其他內容、符號連結、別人的檔案、太大的檔案一律拒絕。
合法的請求才呼叫 QTS 自己的 qs_util 新增或刪除 DHCP 保留，讀回 nm_dhcpd.conf 與 dhcpd 設定、
確認 dhcpd 在跑，把兩個設定檔權限改回 644,結果寫到 <DIR>/results/<id>.res。
每筆請求以 local0.notice 送 syslog。同時只會有一個在執行。
TXT
}

CONF="$(cd "$(dirname "$0")" && pwd)/helper.conf"
CMD=""
while [ $# -gt 0 ]; do
    case "$1" in
        --conf) [ $# -ge 2 ] || { usage >&2; exit 2; }; CONF=$2; shift 2 ;;
        -h|--help|help) usage; exit 0 ;;
        run) CMD=run; shift ;;
        *) usage >&2; exit 2 ;;
    esac
done
[ "$CMD" = run ] || { usage >&2; exit 2; }

TAG=nas-dhcp-helper
SYSLOG_HOST=""
SYSLOG_PORT=514

say() {
    local ts host
    if [ -n "$SYSLOG_HOST" ]; then
        ts="$(date '+%b %e %H:%M:%S')"
        host="$(hostname 2>/dev/null || uname -n)"
        if { printf '<133>%s %s %s: %s\n' "$ts" "$host" "$TAG" "$1" > "/dev/tcp/$SYSLOG_HOST/$SYSLOG_PORT"; } 2>/dev/null; then
            return 0
        fi
    fi
    logger -t "$TAG" -p local0.notice "$1" 2>/dev/null || true
}

fail() { echo "$TAG: $1" >&2; say "停止:$1"; exit 1; }

for v in $(compgen -v CF_); do unset "$v"; done
[ -f "$CONF" ] && [ ! -L "$CONF" ] || { echo "$TAG: 找不到設定檔 $CONF" >&2; exit 1; }
n=0
while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    [[ "$line" =~ ^([A-Z][A-Z_]*)=([A-Za-z0-9._/,:-]*)$ ]] || { echo "$TAG: 設定檔第 $n 行格式不對" >&2; exit 1; }
    printf -v "CF_${BASH_REMATCH[1]}" '%s' "${BASH_REMATCH[2]}"
done < "$CONF"
for k in DIR IFACE NET MIN MAX REQ_UID; do
    v="CF_$k"
    [ -n "${!v:-}" ] || { echo "$TAG: 設定檔缺少 $k" >&2; exit 1; }
done
DIR=${CF_DIR:-}
IFACE=${CF_IFACE:-}
NET=${CF_NET:-}
MIN=${CF_MIN:-}
MAX=${CF_MAX:-}
REQ_UID=${CF_REQ_UID:-}
PROTECT=${CF_PROTECT:-}
SYSLOG_HOST=${CF_SYSLOG_HOST:-}
SYSLOG_PORT=${CF_SYSLOG_PORT:-514}
LOOP_SECONDS=${CF_LOOP_SECONDS:-55}
INTERVAL=${CF_INTERVAL:-2}
WAIT_SECONDS=${CF_WAIT_SECONDS:-30}
QS_UTIL=${CF_QS_UTIL:-/sbin/qs_util}
NM_CONF=${CF_NM_CONF:-/etc/config/nm_dhcpd.conf}
DHCPD_CONF=${CF_DHCPD_CONF:-/etc/dhcp/dhcpd_${IFACE}.conf}
DHCPD_BIN=${CF_DHCPD_BIN:-/usr/local/sbin/dhcpd}
DHCPD_PID=${CF_DHCPD_PID:-/var/lib/dhcpd/${IFACE}.pid}
PS_CMD=${CF_PS_CMD:-/bin/ps}
CACHE_DIR=${CF_CACHE_DIR:-/var/cache/netmgr}

for v in DIR QS_UTIL NM_CONF DHCPD_CONF DHCPD_BIN DHCPD_PID PS_CMD CACHE_DIR; do
    [[ "${!v}" =~ ^/[A-Za-z0-9._/-]+$ ]] || { echo "$TAG: 設定檔的 $v 要是絕對路徑" >&2; exit 1; }
done
[[ "$IFACE" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "$TAG: 設定檔的 IFACE 不正確" >&2; exit 1; }
[[ "$NET" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || { echo "$TAG: 設定檔的 NET 要像 192.0.2" >&2; exit 1; }
for v in MIN MAX REQ_UID LOOP_SECONDS WAIT_SECONDS SYSLOG_PORT; do
    [[ "${!v}" =~ ^[0-9]{1,6}$ ]] || { echo "$TAG: 設定檔的 $v 要是數字" >&2; exit 1; }
done
[[ "$INTERVAL" =~ ^[0-9]+(\.[0-9]+)?$ ]] || { echo "$TAG: 設定檔的 INTERVAL 要是數字" >&2; exit 1; }
[[ "$PROTECT" =~ ^[0-9,]*$ ]] || { echo "$TAG: 設定檔的 PROTECT 只能是數字和逗號" >&2; exit 1; }
[ -z "$SYSLOG_HOST" ] || [[ "$SYSLOG_HOST" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || { echo "$TAG: 設定檔的 SYSLOG_HOST 不正確" >&2; exit 1; }
MIN=$((10#$MIN)); MAX=$((10#$MAX))
[ "$MIN" -ge 1 ] && [ "$MAX" -le 254 ] && [ "$MIN" -le "$MAX" ] || { echo "$TAG: 設定檔的 MIN/MAX 要在 1~254" >&2; exit 1; }

REQ="$DIR/requests"
RES="$DIR/results"
WORK="$DIR/work"
LOCK="$WORK/lock"

root_only() {
    local m o
    [ -e "$1" ] && [ ! -L "$1" ] || return 1
    o=$(stat -c %u "$1" 2>/dev/null) || return 1
    m=$(stat -c %a "$1" 2>/dev/null) || return 1
    [ "$o" = 0 ] || return 1
    (( (8#$m & 8#022) == 0 ))
}

for p in "$DIR" "$RES" "$WORK" "$CONF" "$CACHE_DIR"; do
    root_only "$p" || fail "$p 不是 root 擁有或其他帳號可寫，不執行"
done
[ -d "$REQ" ] && [ ! -L "$REQ" ] || fail "$REQ 不是資料夾，不執行"
[ "$(stat -c %u "$REQ")" = "$REQ_UID" ] || fail "$REQ 的擁有者不是設定的帳號，不執行"

take_lock() {
    local p
    if mkdir "$LOCK" 2>/dev/null; then echo $$ > "$LOCK/pid"; return 0; fi
    p=$(cat "$LOCK/pid" 2>/dev/null || true)
    if [[ "$p" =~ ^[0-9]+$ ]] && kill -0 "$p" 2>/dev/null && tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q 'nas-dhcp-helper-root\.sh'; then return 1; fi
    rm -rf "$LOCK"
    mkdir "$LOCK" 2>/dev/null || return 1
    echo $$ > "$LOCK/pid"
}

sect() {
    awk -v ifc="$IFACE" '
        function flush(  i) { if (ifn == ifc) for (i = 1; i <= c; i++) print L[i]; c = 0; ifn = "" }
        /^\[/ { flush(); next }
        {
            if (match($0, /^[ \t]*[A-Za-z_]+[ \t]*=/)) {
                k = substr($0, RSTART, RLENGTH); v = substr($0, RLENGTH + 1)
                gsub(/[ \t=]/, "", k); sub(/^[ \t]+/, "", v); sub(/[ \t\r]+$/, "", v)
                L[++c] = k "=" v
                if (k == "ifname") ifn = v
            }
        }
        END { flush() }' "$NM_CONF"
}

reservations() {
    sect | sed -n 's/^reserved_ip=//p' | grep -o '{[^}]*}' \
        | sed -n 's/.*"Device_name":"\([^"]*\)".*"IP_address":"\([^"]*\)".*"MAC_address":"\([^"]*\)".*/\1|\3|\2/p' \
        | awk -F'|' '{ print $1 "|" tolower($2) "|" $3 }'
}

dhcpd_has() {
    awk -v mode="$1" -v n="$2" -v m="$3" -v ip="$4" '
        /^[ \t]*host[ \t].*\{/ { inb = 1; dn = ""; hw = ""; fa = ""; next }
        inb && /^[ \t]*}/ { if (dn == n && hw == m && fa == ip) f = 1; if (dn == n || hw == m || fa == ip) a = 1; inb = 0; next }
        inb {
            l = tolower($0)
            if (match(l, /#dev_name "[^"]*"/)) dn = substr(l, RSTART + 11, RLENGTH - 12)
            if (l ~ /hardware ethernet/) { x = l; sub(/.*hardware ethernet[ \t]+/, "", x); sub(/[ \t]*;.*/, "", x); hw = x }
            if (l ~ /fixed-address/) { x = l; sub(/.*fixed-address[ \t]+/, "", x); sub(/[ \t]*;.*/, "", x); fa = x }
        }
        END { if (mode == "exact") exit f ? 0 : 1; exit a ? 0 : 1 }' "$DHCPD_CONF"
}

fix_modes() {
    local f m
    for f in "$NM_CONF" "$DHCPD_CONF"; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        m=$(stat -c %a "$f" 2>/dev/null) || continue
        if (( (8#$m & 8#022) != 0 )); then chmod go-w "$f" && MODEFIX="$MODEFIX ${f##*/}:$m"; fi
    done
}

netcfg() { sect | grep -E '^(dhcp_ip_range_s|dhcp_ip_range_e|dhcp_mask|dhcp_status|option_routers|DNS_primary|DNS_secondary|max_lease_time|domain_name)=' | sort; }

dhcpd_pid() { tr -dc '0-9' < "$DHCPD_PID" 2>/dev/null || true; }

result() {
    local id=$1 st=$2 rc=$3 msg=$4 extra=${5:-} t
    t="$RES/.$id.tmp"
    rm -f "$t"
    { printf 'status=%s\nrc=%s\nmsg=%s\n' "$st" "$rc" "$msg"; [ -z "$extra" ] || printf '%s\n' "$extra"; } > "$t"
    chmod 644 "$t"
    mv -f "$t" "$RES/$id.res"
}

reject() { result "$1" error "-" "$2"; say "請求 $1 拒絕:$2"; }

octet_ok() {
    local ip=$1 o s e x
    o=${ip##*.}
    [ "$o" -ge "$MIN" ] && [ "$o" -le "$MAX" ] || { WHY="IP 不在保留範圍 $NET.$MIN~$NET.$MAX"; return 1; }
    s=$(sect | sed -n 's/^dhcp_ip_range_s=//p' | head -n1)
    e=$(sect | sed -n 's/^dhcp_ip_range_e=//p' | head -n1)
    if [ "${s%.*}" = "$NET" ] && [ "${e%.*}" = "$NET" ] && [ "$o" -ge "${s##*.}" ] && [ "$o" -le "${e##*.}" ]; then
        WHY="IP 在 DHCP 動態範圍"; return 1
    fi
    for x in $(sect | sed -n 's/^\(option_routers\|DNS_primary\|DNS_secondary\)=//p'); do
        [ "$x" != "$ip" ] || { WHY="IP 是閘道或 DNS"; return 1; }
    done
    [[ ",$PROTECT," != *",$o,"* ]] || { WHY="IP 在保護清單"; return 1; }
    return 0
}

verify() {
    local act=$1 name=$2 mac=$3 ip=$4 i nm dh
    for ((i = 0; i <= WAIT_SECONDS; i++)); do
        fix_modes
        nm=0; dh=0
        if reservations | grep -qxF "$name|$mac|$ip"; then nm=1; fi
        if [ "$act" = add ]; then
            dhcpd_has exact "$name" "$mac" "$ip" && dh=1
            [ "$nm" = 1 ] && [ "$dh" = 1 ] && return 0
        else
            reservations | awk -F'|' -v n="$name" -v m="$mac" -v i="$ip" '$1 == n || $2 == m || $3 == i { f = 1 } END { exit f ? 0 : 1 }' || nm=2
            dhcpd_has any "$name" "$mac" "$ip" || dh=2
            [ "$nm" = 2 ] && [ "$dh" = 2 ] && return 0
        fi
        [ "$i" -lt "$WAIT_SECONDS" ] && sleep 1
    done
    return 1
}

dhcpd_up() {
    local i
    for ((i = 0; i <= WAIT_SECONDS; i++)); do
        "$PS_CMD" 2>/dev/null | grep -F -- "-cf $DHCPD_CONF" | grep -q dhcpd && return 0
        [ "$i" -lt "$WAIT_SECONDS" ] && sleep 1
    done
    return 1
}

handle() {
    local id=$1 w=$2 body act name mac ip r rn rm ri hit verb rc oldpid newpid restarted tf others netcfg
    if [ -L "$w" ] || [ ! -f "$w" ]; then reject "$id" "不是一般檔案"; return; fi
    [ "$(stat -c %u "$w")" = "$REQ_UID" ] || { reject "$id" "檔案擁有者不對"; return; }
    [ "$(stat -c %h "$w")" = 1 ] || { reject "$id" "檔案有硬連結"; return; }
    [ "$(stat -c %s "$w")" -le 128 ] || { reject "$id" "檔案太大"; return; }
    body=$(head -c 128 "$w")
    [[ "$body" =~ ^(add|del)\ ([a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?)\ ([0-9a-f]{2}(:[0-9a-f]{2}){5})\ ([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.(0|[1-9][0-9]{0,2}))$ ]] \
        || { reject "$id" "格式不對(只接受 add|del 名稱 MAC IP)"; return; }
    act=${BASH_REMATCH[1]}; name=${BASH_REMATCH[2]}; mac=${BASH_REMATCH[4]}; ip=${BASH_REMATCH[6]}
    [ "${ip%.*}" = "$NET" ] || { reject "$id" "IP 不在網段 $NET.0/24"; return; }
    [ $((16#${mac:0:2} & 1)) -eq 0 ] || { reject "$id" "MAC 是群播位址"; return; }
    [ "$mac" != 00:00:00:00:00:00 ] || { reject "$id" "MAC 不能全是 0"; return; }
    WHY=""
    octet_ok "$ip" || { reject "$id" "$WHY"; return; }
    [ "$(sect | sed -n 's/^ifname=//p' | head -n1)" = "$IFACE" ] || { reject "$id" "DHCP 設定裡沒有介面 $IFACE"; return; }
    hit=0
    while IFS='|' read -r rn rm ri; do
        [ -n "$rn" ] || continue
        if [ "$rn" = "$name" ] && [ "$rm" = "$mac" ] && [ "$ri" = "$ip" ]; then hit=2; continue; fi
        if [ "$rn" = "$name" ] || [ "$rm" = "$mac" ] || [ "$ri" = "$ip" ]; then
            [ "$hit" = 2 ] || hit=1
            r="$rn $rm $ri"
        fi
    done <<< "$(reservations)"
    if [ "$act" = add ]; then
        [ "$hit" != 1 ] || { reject "$id" "名稱、MAC 或 IP 已經保留給別的項目($r)"; return; }
        if [ "$hit" = 2 ]; then result "$id" ok 0 "已經有 $name $mac $ip,沒有變更"; say "add $name $mac $ip ok(已存在，沒有變更)"; return; fi
        verb=POST
    else
        if [ "$hit" = 0 ]; then result "$id" ok 0 "沒有 $name 的保留，沒有變更"; say "del $name $mac $ip ok(本來就沒有)"; return; fi
        [ "$hit" = 2 ] || { reject "$id" "名稱、MAC、IP 和現有保留不完全相同"; return; }
        verb=DELETE
    fi
    oldpid=$(dhcpd_pid)
    others=$(reservations | grep -vxF "$name|$mac|$ip" | sort)
    netcfg=$(netcfg)
    tf="$CACHE_DIR/$(date +%s)$$_dhcp_set_reserved_ips_temp.json"
    if [ -e "$tf" ] || [ -L "$tf" ]; then reject "$id" "暫存檔已經存在"; return; fi
    if ! ( set -C; umask 077; printf '{"%s": [{"Device_name": "%s", "IP_address": "%s", "MAC_address": "%s", "ifname": "%s"}]}\n' "$verb" "$name" "$ip" "$mac" "$IFACE" > "$tf" ) 2>/dev/null; then
        reject "$id" "沒辦法寫暫存檔"; return
    fi
    "$QS_UTIL" -M dhcp -A set_reserved_ips -I "$IFACE" --file_path "$tf" > "$WORK/qs.out" 2>&1
    rc=$?
    rm -f "$WORK/qs.out"
    MODEFIX=""
    fix_modes
    if [ "$rc" != 0 ]; then
        rm -f "$tf"
        result "$id" error "$rc" "qs_util 失敗" "modefix=${MODEFIX# }"
        say "$act $name $mac $ip 失敗:qs_util 結束碼 $rc"
        return
    fi
    if ! verify "$act" "$name" "$mac" "$ip"; then
        rm -f "$tf"
        fix_modes
        result "$id" error "$rc" "qs_util 回 0,但讀回設定不符" "modefix=${MODEFIX# }"
        say "$act $name $mac $ip 失敗:qs_util 回 0 但讀回設定不符"
        return
    fi
    rm -f "$tf"
    fix_modes
    if [ "$(reservations | grep -vxF "$name|$mac|$ip" | sort)" != "$others" ] || [ "$(netcfg)" != "$netcfg" ]; then
        result "$id" error "$rc" "其他保留或 DHCP 設定被改到，請對照備份檢查" "modefix=${MODEFIX# }"
        say "$act $name $mac $ip 失敗:其他保留或 DHCP 設定被改到"
        return
    fi
    if ! "$DHCPD_BIN" -t -cf "$DHCPD_CONF" >/dev/null 2>&1; then
        result "$id" error "$rc" "dhcpd 設定檢查沒過" "modefix=${MODEFIX# }"
        say "$act $name $mac $ip 失敗:dhcpd 設定檢查沒過"
        return
    fi
    if ! dhcpd_up; then
        result "$id" error "$rc" "dhcpd 沒有在跑" "modefix=${MODEFIX# }"
        say "$act $name $mac $ip 失敗:dhcpd 沒有在跑"
        return
    fi
    newpid=$(dhcpd_pid)
    restarted=no
    [ -n "$newpid" ] && [ "$newpid" != "$oldpid" ] && restarted=yes
    fix_modes
    result "$id" ok "$rc" "$act $name $mac $ip 完成" "restarted=$restarted"$'\n'"modefix=${MODEFIX# }"
    say "$act $name $mac $ip ok(dhcpd 重新啟動:$restarted${MODEFIX:+,權限改回 644:${MODEFIX# }})"
}

process_all() {
    local f b id w
    for f in "$REQ"/*; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        b=${f##*/}
        id=""
        [[ "$b" =~ ^([A-Za-z0-9_-]{1,64})\.req$ ]] && id=${BASH_REMATCH[1]}
        case "$b" in *.req) ;; *) [ -n "$id" ] || continue ;; esac
        w="$WORK/req.$$"
        rm -rf -- "$w"
        mv -f -- "$f" "$w" 2>/dev/null || continue
        if [ -z "$id" ]; then
            rm -rf -- "$w"
            say "刪掉一個檔名不合規則的請求檔"
            continue
        fi
        handle "$id" "$w"
        rm -rf -- "$w"
    done
}

take_lock || exit 0
trap 'rm -rf "$LOCK"' EXIT
END=$((SECONDS + LOOP_SECONDS))
while :; do
    process_all
    : > "$RES/.last-run"
    find "$RES" -name '*.res' -mtime +7 -exec rm -f {} \; 2>/dev/null
    [ "$SECONDS" -lt "$END" ] || break
    sleep "$INTERVAL"
done
