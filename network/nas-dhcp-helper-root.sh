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
  lease <秒數>（600 到 604800）
名稱是小寫英數字與 -(1~32 字，開頭結尾不能是 -),
MAC 是 aa:bb:cc:dd:ee:ff,IP 要在設定的網段與保留範圍內，不能是動態範圍、閘道、DNS、
保護清單裡的位址。其他內容、符號連結、別人的檔案、太大的檔案一律拒絕。
合法的請求才呼叫 QTS 自己的 qs_util 新增或刪除 DHCP 保留、調整租期，讀回 nm_dhcpd.conf 與 dhcpd 設定、
確認 dhcpd 在跑、寫入後確認檔案權限，結果寫到 <DIR>/results/<id>.res。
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
        if command -v timeout >/dev/null 2>&1; then
            if printf '<133>%s %s %s: %s\n' "$ts" "$host" "$TAG" "$1" | timeout 5 bash -c 'cat > "/dev/tcp/$0/$1"' "$SYSLOG_HOST" "$SYSLOG_PORT" 2>/dev/null; then
                return 0
            fi
        elif { printf '<133>%s %s %s: %s\n' "$ts" "$host" "$TAG" "$1" > "/dev/tcp/$SYSLOG_HOST/$SYSLOG_PORT"; } 2>/dev/null; then
            return 0
        fi
    fi
    logger -t "$TAG" -p local0.notice "$1" 2>/dev/null || true
}

fail() { echo "$TAG: $1" >&2; say "停止:$1"; exit 1; }

root_only() {
    local m o
    [ -e "$1" ] && [ ! -L "$1" ] || return 1
    o=$(stat -c %u "$1" 2>/dev/null) || return 1
    m=$(stat -c %a "$1" 2>/dev/null) || return 1
    [ "$o" = 0 ] || return 1
    (( (8#$m & 8#022) == 0 )) || return 1
    no_acl_w "$1"
}

no_acl_w() {
    command -v getfacl >/dev/null 2>&1 || return 0
    [ -z "$(getfacl -cpn "$1" 2>/dev/null | awk -F: '
        /^default:/ { next }
        $1 == "mask" { mask = substr($3, 1, 3) }
        ($1 == "user" || $1 == "group") && $2 != "" { n++; p[n] = substr($3, 1, 3) }
        END { for (i = 1; i <= n; i++) if (substr(p[i], 2, 1) == "w" && (mask == "" || substr(mask, 2, 1) == "w")) print i }')" ]
}

parents_ok() {
    local d=$1 strict=1 o m
    while [ "$d" != / ]; do
        d=$(dirname "$d")
        [ ! -L "$d" ] || return 1
        o=$(stat -c %u "$d" 2>/dev/null) || return 1
        m=$(stat -c %a "$d" 2>/dev/null) || return 1
        [ "$o" = 0 ] || return 1
        if (( (8#$m & 8#022) != 0 )) && { [ -n "$strict" ] || (( (8#$m & 8#1000) == 0 )); }; then return 1; fi
        no_acl_w "$d" || return 1
        strict=""
    done
}

pre_fail() { echo "$TAG: $1" >&2; logger -t "$TAG" -p local0.notice "停止:$1" 2>/dev/null || true; exit 1; }

SELF=$(cd "$(dirname "$0")" && pwd -P)/$(basename "$0")
root_only "$SELF" || pre_fail "$SELF 不是 root 擁有或其他帳號可寫，不執行"
root_only "$(dirname "$SELF")" || pre_fail "$(dirname "$SELF") 不是 root 擁有或其他帳號可寫，不執行"
for v in $(compgen -v CF_); do unset "$v"; done
[ -f "$CONF" ] && [ ! -L "$CONF" ] || { echo "$TAG: 找不到設定檔 $CONF" >&2; exit 1; }
root_only "$CONF" || pre_fail "$CONF 不是 root 擁有或其他帳號可寫，不執行"
root_only "$(dirname "$CONF")" || pre_fail "$(dirname "$CONF") 不是 root 擁有或其他帳號可寫，不執行"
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
PROC_DIR=${CF_PROC_DIR:-/proc}

for v in DIR QS_UTIL NM_CONF DHCPD_CONF DHCPD_BIN DHCPD_PID PS_CMD CACHE_DIR PROC_DIR; do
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


for p in "$DIR" "$RES" "$WORK" "$CONF" "$CACHE_DIR"; do
    root_only "$p" || fail "$p 不是 root 擁有或其他帳號可寫，不執行"
done
[ -d "$REQ" ] && [ ! -L "$REQ" ] || fail "$REQ 不是資料夾，不執行"
[ "$(stat -c %u "$REQ")" = "$REQ_UID" ] || fail "$REQ 的擁有者不是設定的帳號，不執行"
m=$(stat -c %a "$REQ")
(( (8#$m & 8#022) == 0 )) && no_acl_w "$REQ" || fail "$REQ 其他帳號可寫，不執行"
parents_ok "$DIR" || fail "$DIR 的上層資料夾不是只有 root 可寫(直接上層也不能是 sticky 的公用資料夾),不執行"

take_lock() {
    local p age
    if mkdir "$LOCK" 2>/dev/null; then echo $$ > "$LOCK/pid"; return 0; fi
    p=$(cat "$LOCK/pid" 2>/dev/null || true)
    if [[ "$p" =~ ^[0-9]+$ ]]; then
        if kill -0 "$p" 2>/dev/null && tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q 'nas-dhcp-helper-root\.sh'; then return 1; fi
    else
        age=$(( $(date +%s) - $(stat -c %Y "$LOCK" 2>/dev/null || echo 0) ))
        [ "$age" -ge 120 ] || return 1
    fi
    rm -rf "$LOCK"
    mkdir "$LOCK" 2>/dev/null || return 1
    echo $$ > "$LOCK/pid"
}

sect() {
    awk -v ifc="$IFACE" '
        function flush(  i) { if (ifn == ifc && hr) { cnt++; if (cnt == 1) for (i = 1; i <= c; i++) print L[i] } c = 0; ifn = ""; hr = 0 }
        /^\[/ { flush(); next }
        {
            if (match($0, /^[ \t]*[A-Za-z_]+[ \t]*=/)) {
                k = substr($0, RSTART, RLENGTH); v = substr($0, RLENGTH + 1)
                gsub(/[ \t=]/, "", k); sub(/^[ \t]+/, "", v); sub(/[ \t\r]+$/, "", v)
                L[++c] = k "=" v
                if (k == "ifname") ifn = v
                if (k == "dhcp_ip_range_s") hr = 1
            }
        }
        END { flush(); if (cnt != 1) exit 3 }' "$NM_CONF"
}

SECT=""
load_sect() {
    SECT=$(sect) && [ -n "$SECT" ] || { WHY="DHCP 設定裡沒有唯一一份介面 $IFACE 的設定"; return 1; }
    [ "$(printf '%s\n' "$SECT" | grep -c '^reserved_ip=')" -le 1 ] || { WHY="DHCP 設定裡 reserved_ip 不只一行"; return 1; }
}

val() { printf '%s\n' "$SECT" | sed -n "s/^$1=//p" | head -n1; }

ipok() {
    local re='^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$'
    [[ "$1" =~ $re ]] || return 1
    [ "${BASH_REMATCH[1]}" -le 255 ] && [ "${BASH_REMATCH[2]}" -le 255 ] && [ "${BASH_REMATCH[3]}" -le 255 ] && [ "${BASH_REMATCH[4]}" -le 255 ]
}

netcheck() {
    local s e
    [ "$(val ifname)" = "$IFACE" ] || { WHY="DHCP 設定裡沒有介面 $IFACE"; return 1; }
    [ "$(val dhcp_status)" = enable ] || { WHY="NAS 的 DHCP 伺服器($IFACE)沒有啟用"; return 1; }
    [ "$(val dhcp_mask)" = 255.255.255.0 ] || { WHY="NAS DHCP 的遮罩不是 /24"; return 1; }
    s=$(val dhcp_ip_range_s); e=$(val dhcp_ip_range_e)
    ipok "$s" && ipok "$e" || { WHY="讀不懂 NAS DHCP 的動態範圍"; return 1; }
    [ "${s%.*}" = "$NET" ] && [ "${e%.*}" = "$NET" ] || { WHY="NAS DHCP 的動態範圍不在設定的網段 $NET.0/24(要重新 install?)"; return 1; }
    [ "${s##*.}" -le "${e##*.}" ] || { WHY="NAS DHCP 的動態範圍起點大於終點"; return 1; }
}

reservations() {
    val reserved_ip | awk -v ifc="$IFACE" '
        function bad(m) { if (err == "") err = m; i = n + 1 }
        function ws() { while (i <= n && index(" \t\r\n", substr(s, i, 1))) i++ }
        function jstr(   c, o) {
            if (substr(s, i, 1) != "\"") { bad("str"); return "" }
            i++; o = ""
            while (i <= n) {
                c = substr(s, i, 1)
                if (c == "\"") { i++; return o }
                if (c == "\\") {
                    c = substr(s, i + 1, 1)
                    if (c == "\"" || c == "\\" || c == "/") { o = o c; i += 2; continue }
                    bad("escape"); return ""
                }
                if (c < " ") { bad("ctrl"); return "" }
                o = o c; i++
            }
            bad("unterminated"); return ""
        }
        function scalar(   st, tok) {
            if (substr(s, i, 1) == "\"") return jstr()
            st = i
            while (i <= n && substr(s, i, 1) ~ /[A-Za-z0-9.+-]/) i++
            tok = substr(s, st, i - st)
            if (tok !~ /^(true|false|null|-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?)$/) bad("value")
            return "\001"
        }
        function obj(   k, v, c) {
            split("", K)
            i++; ws()
            if (substr(s, i, 1) == "}") { i++; return }
            while (err == "") {
                k = jstr(); if (err != "") return
                if (k in K) { bad("dupkey"); return }
                ws(); if (substr(s, i, 1) != ":") { bad("colon"); return }
                i++; ws()
                v = scalar(); if (err != "") return
                K[k] = v
                ws(); c = substr(s, i, 1)
                if (c == ",") { i++; ws(); continue }
                if (c == "}") { i++; return }
                bad("objsep")
            }
        }
        function item(   nm, mc, ip) {
            if (!("Device_name" in K) || !("IP_address" in K) || !("MAC_address" in K)) { bad("missing"); return }
            if (("ifname" in K) && K["ifname"] != ifc) return
            nm = K["Device_name"]; mc = tolower(K["MAC_address"]); ip = K["IP_address"]
            if (nm !~ /^[A-Za-z0-9._-]+$/) { bad("name"); return }
            if (mc !~ /^[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]$/) { bad("mac"); return }
            if (ip !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) { bad("ip"); return }
            out = out nm "|" mc "|" ip "\n"
        }
        { s = s $0 }
        END {
            n = length(s); i = 1; err = ""; out = ""
            ws()
            if (i <= n) {
                if (substr(s, i, 1) != "[") bad("array")
                else {
                    i++; ws()
                    if (substr(s, i, 1) == "]") i++
                    else while (err == "") {
                        if (substr(s, i, 1) != "{") { bad("obj"); break }
                        obj(); if (err != "") break
                        item(); if (err != "") break
                        ws(); c = substr(s, i, 1)
                        if (c == ",") { i++; ws(); continue }
                        if (c == "]") { i++; break }
                        bad("arrsep")
                    }
                }
                ws()
                if (err == "" && i <= n) bad("trailing")
            }
            if (err != "") exit 2
            printf "%s", out
        }'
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

NM_MODE=""
DH_MODE=""
WROTE=""
snap_modes() {
    NM_MODE=$(stat -c %a "$NM_CONF" 2>/dev/null || true)
    DH_MODE=$(stat -c %a "$DHCPD_CONF" 2>/dev/null || true)
    [[ "$NM_MODE" =~ ^[0-7]{3,4}$ ]] || NM_MODE=644
    [[ "$DH_MODE" =~ ^[0-7]{3,4}$ ]] || DH_MODE=644
}

fix_one() {
    local f=$1 want=$2 m
    [ -f "$f" ] && [ ! -L "$f" ] || return 1
    want=$(printf '%o' $(( 8#$want & ~8#022 )))
    m=$(stat -c %a "$f" 2>/dev/null) || return 1
    [ "$m" = "$want" ] || chmod "$want" "$f" 2>/dev/null || return 1
    [ "$(stat -c %a "$f" 2>/dev/null)" = "$want" ]
}

fix_modes() {
    local r=0
    fix_one "$NM_CONF" "$NM_MODE" || r=1
    fix_one "$DHCPD_CONF" "$DH_MODE" || r=1
    return "$r"
}

netcfg() { printf '%s\n' "$SECT" | grep -E '^(dhcp_ip_range_s|dhcp_ip_range_e|dhcp_mask|dhcp_status|option_routers|DNS_primary|DNS_secondary|max_lease_time|domain_name)=' | sort; }

dhcpd_pid() { tr -dc '0-9' 2>/dev/null < "$DHCPD_PID" || true; }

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
    s=$(val dhcp_ip_range_s); e=$(val dhcp_ip_range_e)
    if [ "$o" -ge "${s##*.}" ] && [ "$o" -le "${e##*.}" ]; then
        WHY="IP 在 DHCP 動態範圍"; return 1
    fi
    for x in $(printf '%s\n' "$SECT" | sed -n 's/^\(option_routers\|DNS_primary\|DNS_secondary\)=//p'); do
        [ "$x" != "$ip" ] || { WHY="IP 是閘道或 DNS"; return 1; }
    done
    [[ ",$PROTECT," != *",$o,"* ]] || { WHY="IP 在保護清單"; return 1; }
    return 0
}

verify() {
    local act=$1 name=$2 mac=$3 ip=$4 i nm dh rs
    for ((i = 0; i <= WAIT_SECONDS; i++)); do
        fix_modes
        nm=0; dh=0
        if load_sect && rs=$(reservations); then
            if printf '%s\n' "$rs" | grep -qxF "$name|$mac|$ip"; then nm=1; fi
            if [ "$act" = add ]; then
                dhcpd_has exact "$name" "$mac" "$ip" && dh=1
                [ "$nm" = 1 ] && [ "$dh" = 1 ] && return 0
            else
                printf '%s\n' "$rs" | awk -F'|' -v n="$name" -v m="$mac" -v i="$ip" '$1 == n || $2 == m || $3 == i { f = 1 } END { exit f ? 0 : 1 }' || nm=2
                dhcpd_has any "$name" "$mac" "$ip" || dh=2
                [ "$nm" = 2 ] && [ "$dh" = 2 ] && return 0
            fi
        fi
        [ "$i" -lt "$WAIT_SECONDS" ] && sleep 1
    done
    return 1
}

dhcpd_live() {
    local p
    p=$(dhcpd_pid)
    if [ -n "$p" ] && [ -r "$PROC_DIR/$p/cmdline" ] \
        && tr '\0' '\n' < "$PROC_DIR/$p/cmdline" | awk -v c="$DHCPD_CONF" 'NR == 1 && $0 ~ /dhcpd$/ { d = 1 } prev == "-cf" && $0 == c { f = 1 } { prev = $0 } END { exit (d && f) ? 0 : 1 }'; then
        return 0
    fi
    "$PS_CMD" w 2>/dev/null | grep -F -- "-cf $DHCPD_CONF" | grep -q dhcpd
}

dhcpd_up() {
    local i
    for ((i = 0; i <= WAIT_SECONDS; i++)); do
        dhcpd_live && return 0
        [ "$i" -lt "$WAIT_SECONDS" ] && sleep 1
    done
    return 1
}

live_ok() {
    local act=$1 name=$2 mac=$3 ip=$4
    if [ "$act" = add ]; then
        dhcpd_has exact "$name" "$mac" "$ip" || { WHY="DHCP 保留已經有，但 dhcpd 設定裡沒有對應的 host 區塊"; return 1; }
    else
        ! dhcpd_has any "$name" "$mac" "$ip" || { WHY="DHCP 保留已經沒有，但 dhcpd 設定裡還有"; return 1; }
    fi
    "$DHCPD_BIN" -t -cf "$DHCPD_CONF" >/dev/null 2>&1 || { WHY="dhcpd 設定檢查沒過"; return 1; }
    dhcpd_up || { WHY="dhcpd 沒有在跑"; return 1; }
}

lease_settings() {
    netcfg | grep -v '^max_lease_time='
    printf '%s\n' "$SECT" | grep -E '^(next_server|file_name|netbios_name_servers)=' | sort
    awk '/^\[/ { section=$0 } /^[ \t]*reserved_ip[ \t]*=/ { print section, $0 }' "$NM_CONF" || return 1
    awk '
        $1 == "host" { host = 1 }
        host || $1 == "range" || ($1 == "option" && ($2 == "routers" || $2 == "domain-name-servers")) { print }
        host && /}/ { host = 0 }
    ' "$DHCPD_CONF"
}

lease_matches() {
    [ "$(val max_lease_time)" = "$1" ] && awk -v n="$1" '
        { sub(/#.*/, "") }
        $1 == "default-lease-time" || $1 == "max-lease-time" {
            count[$1]++
            if ($0 !~ ("^[ \t]*" $1 "[ \t]+" n "[ \t]*;[ \t]*$")) bad=1
        }
        END { exit (bad || count["default-lease-time"] != 1 || count["max-lease-time"] != 1) }
    ' "$DHCPD_CONF"
}

edit_lease() {
    local id=$1 n=$2 key v dns before after backup="" rc=0 i msg="沒有變更" err=""
    local -a args
    (( n >= 600 && n <= 604800 )) || { reject "$id" "租期須為 600 到 604800 秒"; return; }
    load_sect && netcheck || { reject "$id" "$WHY"; return; }
    args=(-M dhcp -A edit -I "$IFACE" --max_lease_time "$n")
    for key in dhcp_ip_range_s dhcp_ip_range_e dhcp_mask next_server file_name domain_name netbios_name_servers DNS_primary DNS_secondary option_routers; do
        v=$(val "$key")
        case "$key" in
            file_name) [[ "$v" != -* && "$v" =~ ^[A-Za-z0-9._/-]*$ ]] ;;
            domain_name) [[ "$v" != -* && "$v" =~ ^[A-Za-z0-9.-]*$ ]] ;;
            *) [ -z "$v" ] || ipok "$v" ;;
        esac || { reject "$id" "$key 格式不符"; return; }
        case "$key" in
            DNS_primary) dns=$v ;;
            DNS_secondary)
                [ -n "$dns" ] || [ -z "$v" ] || { reject "$id" "設定 DNS_secondary 前須先設定 DNS_primary"; return; }
                [ -z "$v" ] || dns="$dns,$v"
                args+=(--domain_name_servers "$dns") ;;
            *) args+=("--$key" "$v") ;;
        esac
    done
    before=$(lease_settings) || { reject "$id" "無法讀取保留"; return; }
    if [ "$(val max_lease_time)" != "$n" ]; then
        backup=$(mktemp -d "$WORK/backup-$(date +%Y%m%d-%H%M%S)-XXXXXX") &&
            (umask 077; cp "$NM_CONF" "$backup/nm_dhcpd.conf" &&
                cp "$DHCPD_CONF" "$backup/dhcpd_${IFACE}.conf" && chmod 600 "$backup"/*) ||
            { reject "$id" "無法備份 DHCP 設定"; return; }
        snap_modes
        WROTE=1
        "$QS_UTIL" "${args[@]}" >/dev/null 2>&1
        rc=$?
        msg="租期已改為 $n 秒"
    fi
    for ((i = 0; i <= WAIT_SECONDS; i++)); do
        [ -z "$backup" ] || fix_modes
        if [ "$rc" != 0 ]; then err="qs_util 失敗"; break; fi
        if ! load_sect || ! lease_matches "$n"; then err="租期讀回不符"
        elif ! after=$(lease_settings) || [ "$after" != "$before" ]; then err="其他 DHCP 設定或保留被改到"
        else err=""; break
        fi
        [ -n "$backup" ] && [ "$i" -lt "$WAIT_SECONDS" ] || break
        sleep 1
    done
    if [ -z "$err" ]; then
        if ! "$DHCPD_BIN" -t -cf "$DHCPD_CONF" >/dev/null 2>&1; then err="dhcpd 設定檢查沒過"
        elif ! dhcpd_up; then err="dhcpd 沒有在跑"
        fi
    fi
    if [ -n "$backup" ] && ! fix_modes; then err="沒辦法恢復設定檔權限"; fi
    if [ -n "$err" ]; then
        result "$id" error "$rc" "$err"
        say "lease $n 失敗:$err"
    else
        result "$id" ok 0 "$msg"
        say "lease $n ok($msg)"
    fi
}

handle() {
    local id=$1 w=$2 body act name mac ip r rn rm ri exact conflict verb rc oldpid newpid restarted tf others netcfg rs
    if [ -L "$w" ] || [ ! -f "$w" ]; then reject "$id" "不是一般檔案"; return; fi
    [ "$(stat -c %u "$w")" = "$REQ_UID" ] || { reject "$id" "檔案擁有者不對"; return; }
    [ "$(stat -c %h "$w")" = 1 ] || { reject "$id" "檔案有硬連結"; return; }
    [ "$(stat -c %s "$w")" -le 128 ] || { reject "$id" "檔案太大"; return; }
    if IFS= read -r -n 129 -d '' body < "$w"; then reject "$id" "請求過長或含有空字元"; return; fi
    body=${body%$'\n'}
    if [[ "$body" =~ ^lease\ ([1-9][0-9]{2,5})$ ]]; then
        edit_lease "$id" "${BASH_REMATCH[1]}"
        return
    fi
    [[ "$body" =~ ^(add|del)\ ([a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?)\ ([0-9a-f]{2}(:[0-9a-f]{2}){5})\ ([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.(0|[1-9][0-9]{0,2}))$ ]] \
        || { reject "$id" "格式不對(只接受 add|del 名稱 MAC IP 或 lease 秒數)"; return; }
    act=${BASH_REMATCH[1]}; name=${BASH_REMATCH[2]}; mac=${BASH_REMATCH[4]}; ip=${BASH_REMATCH[6]}
    [ "${ip%.*}" = "$NET" ] || { reject "$id" "IP 不在網段 $NET.0/24"; return; }
    [ $((16#${mac:0:2} & 1)) -eq 0 ] || { reject "$id" "MAC 是群播位址"; return; }
    [ "$mac" != 00:00:00:00:00:00 ] || { reject "$id" "MAC 不能全是 0"; return; }
    WHY=""
    load_sect && netcheck && octet_ok "$ip" || { reject "$id" "$WHY"; return; }
    rs=$(reservations) || { reject "$id" "NAS 的 DHCP 保留(reserved_ip)格式看不懂，不處理"; return; }
    exact=0; conflict=0; r=""
    while IFS='|' read -r rn rm ri; do
        [ -n "$rn" ] || continue
        if [ "$rn" = "$name" ] && [ "$rm" = "$mac" ] && [ "$ri" = "$ip" ]; then exact=$((exact + 1)); continue; fi
        if [ "$rn" = "$name" ] || [ "$rm" = "$mac" ] || [ "$ri" = "$ip" ]; then conflict=1; r="$rn $rm $ri"; fi
    done <<< "$rs"
    [ "$exact" -le 1 ] || { reject "$id" "NAS 的 DHCP 保留裡 $name 重複，請先在 NAS 網頁整理"; return; }
    if [ "$conflict" = 1 ]; then
        if [ "$act" = add ]; then reject "$id" "名稱、MAC 或 IP 已經保留給別的項目($r)"; else reject "$id" "名稱、MAC、IP 和現有保留不完全相同($r)"; fi
        return
    fi
    if [ "$act" = add ] && [ "$exact" = 1 ]; then
        live_ok add "$name" "$mac" "$ip" || { result "$id" error "-" "已經有 $name $mac $ip,但 $WHY"; say "add $name $mac $ip 失敗:$WHY"; return; }
        result "$id" ok 0 "已經有 $name $mac $ip,沒有變更"; say "add $name $mac $ip ok(已存在，沒有變更)"; return
    fi
    if [ "$act" = del ] && [ "$exact" = 0 ]; then
        live_ok del "$name" "$mac" "$ip" || { result "$id" error "-" "沒有 $name 的保留，但 $WHY"; say "del $name $mac $ip 失敗:$WHY"; return; }
        result "$id" ok 0 "沒有 $name 的保留，沒有變更"; say "del $name $mac $ip ok(本來就沒有)"; return
    fi
    verb=POST
    [ "$act" = add ] || verb=DELETE
    oldpid=$(dhcpd_pid)
    others=$(printf '%s\n' "$rs" | grep -vxF "$name|$mac|$ip" | sort)
    netcfg=$(netcfg)
    snap_modes
    tf="$CACHE_DIR/$(date +%s)$$_dhcp_set_reserved_ips_temp.json"
    if [ -e "$tf" ] || [ -L "$tf" ]; then reject "$id" "暫存檔已經存在"; return; fi
    if ! ( set -C; umask 077; printf '{"%s": [{"Device_name": "%s", "IP_address": "%s", "MAC_address": "%s", "ifname": "%s"}]}\n' "$verb" "$name" "$ip" "$mac" "$IFACE" > "$tf" ) 2>/dev/null; then
        reject "$id" "沒辦法寫暫存檔"; return
    fi
    WROTE=1
    "$QS_UTIL" -M dhcp -A set_reserved_ips -I "$IFACE" --file_path "$tf" > "$WORK/qs.out" 2>&1
    rc=$?
    rm -f "$WORK/qs.out"
    fix_modes
    if [ "$rc" != 0 ]; then
        rm -f "$tf"
        perm_result "$id" "$rc" "qs_util 失敗"
        say "$act $name $mac $ip 失敗:qs_util 結束碼 $rc"
        return
    fi
    if ! verify "$act" "$name" "$mac" "$ip"; then
        rm -f "$tf"
        perm_result "$id" "$rc" "qs_util 回 0,但讀回設定不符"
        say "$act $name $mac $ip 失敗:qs_util 回 0 但讀回設定不符"
        return
    fi
    rm -f "$tf"
    if ! load_sect || ! rs=$(reservations) || [ "$(printf '%s\n' "$rs" | grep -vxF "$name|$mac|$ip" | sort)" != "$others" ] || [ "$(netcfg)" != "$netcfg" ]; then
        perm_result "$id" "$rc" "其他保留或 DHCP 設定被改到，請對照備份檢查"
        say "$act $name $mac $ip 失敗:其他保留或 DHCP 設定被改到"
        return
    fi
    if ! "$DHCPD_BIN" -t -cf "$DHCPD_CONF" >/dev/null 2>&1; then
        perm_result "$id" "$rc" "dhcpd 設定檢查沒過"
        say "$act $name $mac $ip 失敗:dhcpd 設定檢查沒過"
        return
    fi
    if ! dhcpd_up; then
        perm_result "$id" "$rc" "dhcpd 沒有在跑"
        say "$act $name $mac $ip 失敗:dhcpd 沒有在跑"
        return
    fi
    newpid=$(dhcpd_pid)
    restarted=no
    [ -n "$newpid" ] && [ "$newpid" != "$oldpid" ] && restarted=yes
    if ! fix_modes; then
        result "$id" error "$rc" "$act $name $mac $ip 已寫入，但沒辦法把設定檔權限恢復成寫入前" "restarted=$restarted"$'\n'"perm=failed"
        say "$act $name $mac $ip 已寫入，但沒辦法恢復設定檔權限"
        return
    fi
    result "$id" ok "$rc" "$act $name $mac $ip 完成" "restarted=$restarted"$'\n'"perm=checked"
    say "$act $name $mac $ip ok(dhcpd 重新啟動:$restarted,已確認檔案權限)"
}

perm_result() {
    if fix_modes; then
        result "$1" error "$2" "$3" "perm=checked"
    else
        result "$1" error "$2" "$3;設定檔權限也沒辦法恢復" "perm=failed"
    fi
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

prune_backups() {
    local d f mtime cutoff
    cutoff=$(( $(date +%s) - 30 * 86400 ))
    for d in "$WORK"/backup-*; do
        [[ ${d##*/} =~ ^backup-[0-9]{8}-[0-9]{6}-[A-Za-z0-9]{6}$ ]] || continue
        [ -d "$d" ] && [ ! -L "$d" ] && [ "$(stat -c %u "$d")" = 0 ] || continue
        mtime=$(stat -c %Y "$d") || continue
        [ "$mtime" -lt "$cutoff" ] || continue
        for f in "$d"/* "$d"/.[!.]* "$d"/..?*; do
            [ -e "$f" ] || [ -L "$f" ] || continue
            [[ ${f##*/} =~ ^(nm_dhcpd|dhcpd_[A-Za-z0-9._-]*)[.]conf$ ]] &&
                [ -f "$f" ] && [ ! -L "$f" ] || continue 2
        done
        rm -f "$d/nm_dhcpd.conf" "$d"/dhcpd_*.conf && rmdir "$d"
    done
}

take_lock || exit 0
on_exit() {
    [ -z "$WROTE" ] || fix_modes || say "結束時沒辦法把設定檔權限修好"
    [ "$(cat "$LOCK/pid" 2>/dev/null)" != "$$" ] || rm -rf "$LOCK"
}
trap on_exit EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
trap 'exit 129' HUP
prune_backups
END=$((SECONDS + LOOP_SECONDS))
while :; do
    process_all
    : > "$RES/.last-run"
    find "$RES" -name '*.res' -mtime +7 -exec rm -f {} \; 2>/dev/null
    [ "$SECONDS" -lt "$END" ] || break
    sleep "$INTERVAL"
done
