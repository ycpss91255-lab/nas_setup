#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
新增、改名或移除一台實驗室主機的固定 IP 與名稱。只要給名稱和 MAC,其他都自動處理:
  1. 自動挑一個沒人用的保留 IP(對照 NAS 的 DHCP 保留、DNS,再 ping / 看 ARP)
  2. NAS 內建 DHCP 伺服器加一筆保留(和網頁上「保留的 IP」是同一個設定)。預設交給 NAS 上的
     DHCP 小幫手(nas-dhcp-helper.sh install 裝一次),不用登入網頁、不用密碼和驗證碼;
     設定檔 DHCP_MODE=api 才改用網頁 API(要密碼與兩步驟驗證碼)
  3. NAS DNS(CoreDNS 的 lab.hosts)同一行加 <名稱>.<網域> 和 <HOSTS_PREFIX>.<名稱>
  4. 這台電腦的 ssh 設定照現有格式加上
  5. 設定檔有 HOSTS_LIST 時，批次工具用的主機清單加一行「<名稱> <SSH_PREFIX>.<名稱>」(remove 時拿掉)
做完會逐項驗證:名稱查得到、dhcpd 設定檢查通過、ssh -G 讀得懂。

用法:
  bash add-host.sh add    <名稱> <MAC> [<名稱> <MAC> ...] [選項]
  bash add-host.sh add    --hosts 名稱=MAC,名稱=MAC,... [選項]
  bash add-host.sh rename <舊> <新> [--dry-run] [--yes] [--config FILE]
  bash add-host.sh remove <名稱> [選項]

選項:
  --hosts LIST          一次加多台，逗號分隔的 名稱=MAC;只登入 NAS 一次，IP 依序挑，逐台驗證
  --ip IP               不要自動挑，用這個 IP(仍會檢查有沒有人用)
  --dry-run             只列出會做什麼，不改任何東西，也不用密碼
  --yes                 不再確認
  --config FILE         站點設定檔，預設是環境變數 ADD_HOST_CONF,
                        沒有的話是 repo 上一層的 conf/add-host.conf
  --password-file FILE  DHCP_MODE=api 時的 NAS 管理員密碼檔(權限 600);沒給就當場輸入
  --otp-stdin           DHCP_MODE=api 時從標準輸入讀兩步驟驗證碼(不在終端機執行時用);
                        沒給而需要時在終端機問
  -h, --help            顯示這份說明

同一個名稱和 MAC 再跑一次不會改任何東西;上次中途失敗時，再跑一次會補完缺的部分。
名稱或 MAC、IP 已經被別台用了就停下來，不會覆蓋。
改之前會把每個要改的檔案備份到設定檔的 BACKUP_DIR,結果送到 NAS 的 syslog。
TXT
    exit "${1:-1}"
}

die() {
    echo "錯誤:$*" >&2
    [ "${STARTED:-0}" = 0 ] || notify "${ACTION} ${NAME} 失敗:$*" 3
    exit 1
}
log()  { echo "==> $*"; }
warn() { echo "警告:$*" >&2; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PY=(python3 "$HERE/hostcfg.py")
ACTION=""; NAME=""; MAC=""; IP_ARG=""; CONFIG="${ADD_HOST_CONF:-}"; PW_FILE=""; OTP=""; DRY=0; YES=0
WORK=""; SID=""; BASE=""; NAS_USER=""; STARTED=0; INHERIT=0; PENDING=""; OTP_STDIN=0
if [ "${ADD_HOST_SESSION_FD:-}" = 6 ] && { true <&6; } 2>/dev/null; then
    IFS= read -r SID <&6 || true
    IFS= read -r BASE <&6 || true
    IFS= read -r NAS_USER <&6 || true
    exec 6<&-
    [ -z "$SID" ] || INHERIT=1
fi
unset ADD_HOST_SESSION_FD
HOSTS_ARG=""
declare -A C=()

cleanup() {
    if [ -n "$PENDING" ]; then rssh "rm -f $PENDING" >/dev/null 2>&1 || true; fi
    if [ -n "$SID" ] && [ "$INHERIT" = 0 ]; then qcurl 10 "${BASE}/cgi-bin/authLogout.cgi" "logout=1&del_client=1&user=${NAS_USER}&sid=${SID}" >/dev/null 2>&1 || true; fi
    [ -z "$WORK" ] || rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

qcurl() {
    local t="$1" url="$2" data="${3:-}" ctype="${4:-}"
    { printf 'url = "%s"\n' "$url"; [ -z "$data" ] || printf 'data-binary = "%s"\n' "$data"; [ -z "$ctype" ] || printf 'header = "Content-Type: %s"\n' "$ctype"; } \
        | curl -q -s ${CURL_TLS[@]+"${CURL_TLS[@]}"} --noproxy '*' --max-time "$t" -K -
}

pos=()
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)       usage 0 ;;
        --hosts)         HOSTS_ARG="${2:?--hosts 要給值}"; shift 2 ;;
        --ip)            IP_ARG="${2:?--ip 要給值}"; shift 2 ;;
        --dry-run)       DRY=1; shift ;;
        --check-only)    CHECK=1; shift ;;
        --yes)           YES=1; shift ;;
        --config)        CONFIG="${2:?--config 要給值}"; shift 2 ;;
        --password-file) PW_FILE="${2:?--password-file 要給值}"; shift 2 ;;
        --otp)           die "--otp 不再接受命令列上的驗證碼(會留在 ps 與 shell 歷史);改用 --otp-stdin,或在終端機輸入" ;;
        --otp-stdin)     OTP_STDIN=1; shift ;;
        -*)              die "不認得的參數:$1(請看 --help)" ;;
        *)               pos+=("$1"); shift ;;
    esac
done
[ ${#pos[@]} -gt 0 ] || usage 1
ACTION="${pos[0]}"
if [ -n "$HOSTS_ARG" ]; then
    [ "$ACTION" = add ] && [ ${#pos[@]} -eq 1 ] || die "--hosts 只能配 add,而且不能再另外給名稱和 MAC"
    IFS=, read -ra hl <<< "$HOSTS_ARG"
    for h in "${hl[@]}"; do
        [[ "$h" == *=* ]] || die "--hosts 每一項要是 名稱=MAC:$h"
        pos+=("${h%%=*}" "${h#*=}")
    done
fi
MULTI=()
if [ "$ACTION" = add ] && [ ${#pos[@]} -gt 3 ]; then
    [ $(( (${#pos[@]} - 1) % 2 )) -eq 0 ] || die "add 要給成對的 <名稱> <MAC>"
    [ -z "$IP_ARG" ] || die "一次加多台時不能用 --ip"
    MULTI=("${pos[@]:1}")
    for ((i=0; i<${#MULTI[@]}; i+=2)); do
        bash "$0" add "${MULTI[i]}" "${MULTI[i+1]}" --check-only >/dev/null || exit 1
        for ((j=0; j<i; j+=2)); do
            [ "${MULTI[i]}" != "${MULTI[j]}" ] || die "名稱重複:${MULTI[i]}"
            [ "$(tr 'A-F-' 'a-f:' <<< "${MULTI[i+1]}")" != "$(tr 'A-F-' 'a-f:' <<< "${MULTI[j+1]}")" ] || die "MAC 重複:${MULTI[i+1]}"
        done
    done
    pos=(add "${MULTI[0]}" "${MULTI[1]}")
fi
case "$ACTION" in
    add)    [ ${#pos[@]} -eq 3 ] || die "add 要給 <名稱> <MAC>"; NAME="${pos[1]}"; MAC="${pos[2]}" ;;
    rename)
        [ ${#pos[@]} -eq 3 ] || die "rename 要給 <舊> <新>"
        NAME="${pos[1]}"; NEW="${pos[2]}"
        [[ "$NEW" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || die "名稱不合規則:$NEW"
        [ "$NAME" != "$NEW" ] || die "名稱相同" ;;
    remove) [ ${#pos[@]} -eq 2 ] || die "remove 要給 <名稱>"; NAME="${pos[1]}" ;;
    *)      usage 1 ;;
esac

[[ "$ACTION" = rename && "$NAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || [[ "$NAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "名稱不合規則(小寫英數字與 -,不能用 - 開頭或結尾):$NAME"

valid_ip() {
    local IFS=. o a
    [[ "$1" =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
    read -ra a <<< "$1"
    for o in "${a[@]}"; do [ "$((10#$o))" -le 255 ] || return 1; done
}

if [ "$ACTION" = add ]; then
    MAC="$(tr 'A-F-' 'a-f:' <<< "$MAC")"
    [[ "$MAC" =~ ^[0-9a-f]{2}(:[0-9a-f]{2}){5}$ ]] || die "MAC 格式不對(例如 02:00:00:00:00:01):${pos[2]}"
    [ $((16#${MAC:0:2} & 1)) -eq 0 ] || die "MAC 是群播位址，不能當主機的 MAC:$MAC"
    [ "$MAC" != 00:00:00:00:00:00 ] || die "MAC 不能全是 0"
fi
[ "${CHECK:-0}" = 0 ] || exit 0
[ -z "$IP_ARG" ] || valid_ip "$IP_ARG" || die "--ip 不正確:$IP_ARG"
if [ "$OTP_STDIN" = 1 ]; then IFS= read -r OTP || true; [ -n "$OTP" ] || die "--otp-stdin 沒有讀到驗證碼"; fi
[ -z "$OTP" ] || [[ "$OTP" =~ ^[0-9]{4,10}$ ]] || die "兩步驟驗證碼只能是數字"
[ "$ACTION" = add ] || [ -z "$IP_ARG" ] || die "remove 不接受 --ip,只看名稱"

[ -n "$CONFIG" ] || CONFIG="$(cd "$HERE/../.." && pwd)/conf/add-host.conf"
[ -r "$CONFIG" ] || die "讀不到設定檔:$CONFIG(從 network/add-host.conf.example 複製一份來改)"
n=0
while IFS= read -r line || [ -n "$line" ]; do
    n=$((n+1))
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=([A-Za-z0-9._@:/,~\ *?=+%-]*)$ ]] || die "設定檔第 ${n} 行格式不對(只能是 KEY=值，值不能有引號、\$、;):$line"
    v="${BASH_REMATCH[2]}"
    while [[ "$v" == *" " ]]; do v="${v% }"; done
    [[ "$v" == \~/* ]] && v="$HOME/${v#\~/}"
    C["${BASH_REMATCH[1]}"]="$v"
done < "$CONFIG"
for k in NAS_SSH DHCP_IF DNS_HOSTS DNS_SERVER DOMAIN POOLS HOSTS_PREFIX SSH_CONF SSH_PREFIX BACKUP_DIR; do
    [ -n "${C[$k]:-}" ] || die "設定檔缺少 $k"
done
: "${C[DHCP_CONF]:=/etc/config/nm_dhcpd.conf}"
: "${C[DHCPD_CONF]:=/etc/dhcp/dhcpd_${C[DHCP_IF]}.conf}"
: "${C[DHCPD_BIN]:=/usr/local/sbin/dhcpd}"
: "${C[NAS_ARP]:=/proc/net/arp}"
: "${C[SYSLOG_PORT]:=514}"
: "${C[WAIT_SECONDS]:=30}"
: "${C[EXCLUDE]:=}"
: "${C[SYSLOG_HOST]:=}"
: "${C[NAS_WEB]:=}"
: "${C[NAS_USER]:=}"
: "${C[NAS_PW_FILE]:=}"
: "${C[NAS_CACERT]:=}"
: "${C[NAS_PIN]:=}"
: "${C[DHCPD_PID]:=/var/lib/dhcpd/${C[DHCP_IF]}.pid}"
: "${C[DHCP_MODE]:=helper}"
: "${C[HELPER_DIR]:=}"
: "${C[HELPER_WAIT]:=150}"
: "${C[HOSTS_LIST]:=}"
case "${C[DHCP_MODE]}" in helper|api) ;; *) die "設定檔的 DHCP_MODE 只能是 helper 或 api:${C[DHCP_MODE]}" ;; esac
if [ "${C[DHCP_MODE]}" = helper ]; then
    [ -n "${C[HELPER_DIR]}" ] || die "DHCP_MODE=helper 時設定檔要有 HELPER_DIR(NAS 上 DHCP 小幫手的資料夾)"
    [[ "${C[HELPER_DIR]}" =~ ^/[A-Za-z0-9._/-]+$ ]] || die "設定檔的 HELPER_DIR 要是絕對路徑，只能有英數字和 ._/-"
    [[ "${C[HELPER_WAIT]}" =~ ^[0-9]{1,4}$ ]] || die "設定檔的 HELPER_WAIT 要是秒數"
    if [ "$ACTION" = rename ]; then
        [[ "$NAME$NEW" != *[A-Z]* && ${#NEW} -le 32 ]] || die "DHCP 小幫手只接受 32 字以內的小寫名稱"
    fi
    [ "${#NAME}" -le 32 ] || die "DHCP 小幫手只接受 32 字以內的名稱:$NAME"
    for ((i=0; i<${#MULTI[@]}; i+=2)); do
        [ "${#MULTI[i]}" -le 32 ] || die "DHCP 小幫手只接受 32 字以內的名稱:${MULTI[i]}(全部都沒有做)"
    done
    : "${C[HELPER_NET]:=}"
    : "${C[HELPER_RANGE]:=}"
    [ -z "${C[HELPER_NET]}" ] || [[ "${C[HELPER_NET]}" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || die "設定檔的 HELPER_NET 要像 192.0.2"
    [ -z "${C[HELPER_RANGE]}" ] || [[ "${C[HELPER_RANGE]}" =~ ^[0-9]{1,3}-[0-9]{1,3}$ ]] || die "設定檔的 HELPER_RANGE 要像 4-149"
fi
for k in DHCP_CONF DHCPD_CONF DHCPD_BIN DHCPD_PID NAS_ARP DNS_HOSTS; do
    [[ "${C[$k]}" =~ ^/[A-Za-z0-9._/@+-]+$ ]] || die "設定檔的 $k 要是絕對路徑，只能有英數字和 ._/@+-:${C[$k]}"
done
[[ "${C[NAS_SSH]}" =~ ^[A-Za-z0-9_][A-Za-z0-9._@-]*$ ]] || die "設定檔的 NAS_SSH 不正確"
[[ "${C[DOMAIN]}" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || die "設定檔的 DOMAIN 不正確(小寫英數字、. 和 -)"
for k in HOSTS_PREFIX SSH_PREFIX; do [[ "${C[$k]}" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || die "設定檔的 $k 不正確"; done
if [ -n "${C[SYSLOG_HOST]}" ]; then
    valid_ip "${C[SYSLOG_HOST]}" || [[ "${C[SYSLOG_HOST]}" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || die "設定檔的 SYSLOG_HOST 不正確"
fi
[[ "${C[SYSLOG_PORT]}" =~ ^[0-9]{1,5}$ ]] || die "設定檔的 SYSLOG_PORT 要是數字"
[[ "${C[EXCLUDE]}" =~ ^[0-9,\ ]*$ ]] || die "設定檔的 EXCLUDE 只能是數字和逗號"
EXCL=""
IFS=', ' read -ra ex_list <<< "${C[EXCLUDE]}"
for o in "${ex_list[@]+"${ex_list[@]}"}"; do
    [ -n "$o" ] || continue
    [[ "$o" =~ ^[0-9]{1,3}$ ]] && [ "$((10#$o))" -ge 1 ] && [ "$((10#$o))" -le 254 ] || die "設定檔的 EXCLUDE 每一項要是 1~254 的數字:$o"
    EXCL="$EXCL,$((10#$o))"
done
EXCL="$EXCL,"
[ -z "${C[NAS_CACERT]}" ] || [ -r "${C[NAS_CACERT]}" ] || die "讀不到 NAS_CACERT:${C[NAS_CACERT]}"
[ -z "${C[NAS_PIN]}" ] || [[ "${C[NAS_PIN]}" =~ ^sha256//[A-Za-z0-9+/=]+(\;sha256//[A-Za-z0-9+/=]+)*$ ]] || die "設定檔的 NAS_PIN 格式要是 sha256//..."
read -ra POOL_LIST <<< "${C[POOLS]}"
for p in "${POOL_LIST[@]}"; do
    [[ "$p" =~ ^([A-Za-z0-9._*?-]+)=([0-9]{1,3})-([0-9]{1,3})$ ]] || die "設定檔 POOLS 的格式不對(要是 名稱樣式=起-迄):$p"
    ps_=$((10#${BASH_REMATCH[2]})); pe_=$((10#${BASH_REMATCH[3]}))
    [ "$ps_" -ge 1 ] && [ "$pe_" -le 254 ] && [ "$ps_" -le "$pe_" ] || die "設定檔 POOLS 的範圍要在 1~254 而且起點不大於終點:$p"
done
[[ "${C[DHCP_IF]}" =~ ^[A-Za-z0-9._-]+$ ]] || die "設定檔的 DHCP_IF 不正確"
valid_ip "${C[DNS_SERVER]}" || die "設定檔的 DNS_SERVER 要是 IP"
[[ "${C[WAIT_SECONDS]}" =~ ^[0-9]+$ ]] || die "設定檔的 WAIT_SECONDS 要是數字"
WAITS="${C[WAIT_SECONDS]}"
[ -z "$PW_FILE" ] && PW_FILE="${C[NAS_PW_FILE]}"
if [ -n "$PW_FILE" ]; then
    [ -r "$PW_FILE" ] || die "讀不到密碼檔:$PW_FILE"
    case "$(stat -c %a "$PW_FILE")" in 600|400) ;; *) die "密碼檔的權限要是 600(chmod 600 $PW_FILE)" ;; esac
fi
LOCAL_FILES=("${C[SSH_CONF]}")
[ -z "${C[HOSTS_LIST]}" ] || LOCAL_FILES+=("${C[HOSTS_LIST]}")
for f in "${LOCAL_FILES[@]}"; do
    if [ "$ACTION" = rename ] && [ "$f" = "${C[HOSTS_FILE]}" ] && [ ! -e "$f" ]; then continue; fi
    [ -r "$f" ] || die "讀不到 $f"
    [ "$DRY" = 1 ] || [ -w "$f" ] || die "沒辦法寫入 $f"
done
for c in python3 dig ping ip getent flock; do command -v "$c" >/dev/null || die "找不到 $c"; done
CURL_TLS=()
if [ -n "${C[NAS_CACERT]}" ]; then CURL_TLS=(--cacert "${C[NAS_CACERT]}"); elif [ -n "${C[NAS_PIN]}" ]; then CURL_TLS=(-k); fi
[ -z "${C[NAS_PIN]}" ] || CURL_TLS+=(--pinnedpubkey "${C[NAS_PIN]}")

FQDN="${NAME}.${C[DOMAIN]}"
WNAME="${C[HOSTS_PREFIX]}.${NAME}"
WORK="$(mktemp -d)"; chmod 700 "$WORK"

nas_options=()
if [ "$ACTION" = rename ]; then nas_options=(-o StrictHostKeyChecking=yes -o UpdateHostKeys=no); fi
rssh() { ssh "${nas_options[@]}" -o BatchMode=yes -o ConnectTimeout=10 "${C[NAS_SSH]}" "$@"; }

fetch_nas() {
    rssh "cat ${C[DHCP_CONF]}" > "$WORK/nm.conf" 2>/dev/null || die "讀不到 NAS 的 ${C[DHCP_CONF]}(ssh ${C[NAS_SSH]})"
    rssh "cat ${C[DHCPD_CONF]}" > "$WORK/dhcpd.conf" 2>/dev/null || die "讀不到 NAS 的 ${C[DHCPD_CONF]}"
    rssh "cat ${C[DNS_HOSTS]}" > "$WORK/lab.hosts" 2>/dev/null || die "讀不到 NAS 的 ${C[DNS_HOSTS]}"
    rssh "cat ${C[NAS_ARP]}" > "$WORK/arp" 2>/dev/null || : > "$WORK/arp"
}

RES=(); USED_FIXED=(); RANGE_S=""; RANGE_E=""; MASK=""; DSTATUS=""
parse_dhcp() {
    local out t a b c
    local query=(dhcp-parse "$WORK/nm.conf" "${C[DHCP_IF]}")
    if [ "$ACTION" = rename ]; then query=(dhcp-rename-parse "$WORK/nm.conf" "${C[DHCP_IF]}" "$NAME" "$NEW"); fi
    out="$("${PY[@]}" "${query[@]}")" || die "NAS 的 DHCP 設定裡沒有介面 ${C[DHCP_IF]}"
    RES=(); USED_FIXED=()
    while IFS='|' read -r t a b c; do
        case "$t" in
            range)  RANGE_S="$a"; RANGE_E="$b" ;;
            mask)   MASK="$a" ;;
            status) DSTATUS="$a" ;;
            used)   USED_FIXED+=("$a") ;;
            res)    RES+=("$a|$b|$c") ;;
        esac
    done <<< "$out"
    [ "$DSTATUS" = enable ] || die "NAS 的 DHCP 伺服器(${C[DHCP_IF]})沒有啟用(dhcp_status=${DSTATUS:-空白})"
    [ "$MASK" = 255.255.255.0 ] || die "目前只支援 /24 網段(NAS DHCP 的遮罩是 ${MASK:-空白})"
    valid_ip "$RANGE_S" && valid_ip "$RANGE_E" || die "讀不懂 NAS DHCP 的動態範圍"
    NET="${RANGE_S%.*}"
}

res_by() {
    local col="$1" val="$2" r
    for r in "${RES[@]}"; do
        IFS='|' read -r -a f <<< "$r"
        [ "${f[$col]}" = "$val" ] && { printf '%s\n' "$r"; return 0; }
    done
    return 1
}

pairs() { "${PY[@]}" hosts-pairs "$1"; }
names_at() { awk -F'\t' -v ip="$1" '$1==ip{print $2}' "$2"; }
ips_of()   { awk -F'\t' -v n="$1" '$2==n{print $1}' "$2"; }

last_octet() { echo "$((10#${1##*.}))"; }
in_dynamic() { local o; o="$(last_octet "$1")"; [ "$o" -ge "$(last_octet "$RANGE_S")" ] && [ "$o" -le "$(last_octet "$RANGE_E")" ]; }
excluded() { [[ "$EXCL" == *",$(last_octet "$1"),"* ]]; }

helper_ip_ok() {
    local o
    [ "${C[DHCP_MODE]}" = helper ] || return 0
    o="$(last_octet "$1")"
    if excluded "$1"; then WHY="$1 在設定檔的 EXCLUDE,DHCP 小幫手不會接受"; return 1; fi
    if [ -n "${C[HELPER_NET]}" ] && [ "${1%.*}" != "${C[HELPER_NET]}" ]; then WHY="$1 不在 DHCP 小幫手的網段 HELPER_NET=${C[HELPER_NET]}"; return 1; fi
    if [ -n "${C[HELPER_RANGE]}" ] && { [ "$o" -lt "$((10#${C[HELPER_RANGE]%-*}))" ] || [ "$o" -gt "$((10#${C[HELPER_RANGE]#*-}))" ]; }; then
        WHY="$1 不在 DHCP 小幫手可以保留的範圍 HELPER_RANGE=${C[HELPER_RANGE]}"; return 1
    fi
    return 0
}

owner_of() {
    local ip="$1" r n
    if r="$(res_by 2 "$ip")"; then IFS='|' read -r n _ <<< "$r"; [ "$n" = "$NAME" ] || { echo "DHCP 保留 $n"; return 0; }; fi
    for n in $(names_at "$ip" "$WORK/dns.pairs"); do [ "$n" = "$FQDN" ] || [ "$n" = "$WNAME" ] || { echo "DNS $n"; return 0; }; done
    for n in "${USED_FIXED[@]}"; do [ "$n" = "$ip" ] && { echo "NAS DHCP 的閘道或 DNS"; return 0; }; done
    return 1
}

ROUTE_OK=0
check_route() {
    local ip="$1" route dev link
    [ "$ROUTE_OK" = 0 ] || return 0
    route="$(ip -4 route get "$ip" 2>/dev/null | head -n1 || true)"
    dev="$(awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}' <<< "$route")"
    link="$( [ -z "$dev" ] || ip -o link show dev "$dev" 2>/dev/null || true)"
    if [ -z "$route" ] || [[ "$route" == *" via "* ]] || [[ "$route" != *" src $NET."* ]] \
        || [[ "$link" != *"link/ether"* ]] || [[ "$link" == *POINTOPOINT* ]] || [[ "$link" == *NOARP* ]]; then
        die "這台電腦沒有直接接在實驗室網段(到 $ip 的路線:${route:-無}),沒辦法確認 IP 有沒有人用;請接上實驗室網段再執行"
    fi
    ROUTE_OK=1
}

SEEN_MAC=""
alive() {
    local ip="$1" up=1
    check_route "$ip"
    SEEN_MAC=""
    ping -c1 -W1 "$ip" >/dev/null 2>&1 && up=0
    SEEN_MAC="$(ip neigh show "$ip" 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="lladdr"){print tolower($(i+1)); exit}}')"
    [ -n "$SEEN_MAC" ] || SEEN_MAC="$(awk -v ip="$ip" '$1==ip && $3=="0x2"{print tolower($4); exit}' "$WORK/arp")"
    [ -n "$SEEN_MAC" ] && up=0
    return "$up"
}

pool_for() {
    local p g r re
    for p in "${POOL_LIST[@]}"; do
        g="${p%%=*}"; r="${p#*=}"
        re="^$(sed 's/\./\\./g; s/\*/.*/g; s/?/./g' <<< "$g")\$"
        if [[ "$NAME" =~ $re ]]; then
            echo "$((10#${r%-*})) $((10#${r#*-}))"; return 0
        fi
    done
    return 1
}

pick_ip() {
    local range s e o ip who
    range="$(pool_for)" || die "名稱 $NAME 不符合設定檔 POOLS 的任何規則;請用 --ip 指定，或在 POOLS 加規則"
    read -r s e <<< "$range"
    for ((o=s; o<=e; o++)); do
        ip="$NET.$o"
        in_dynamic "$ip" && continue
        excluded "$ip" && continue
        helper_ip_ok "$ip" || continue
        who="$(owner_of "$ip")" && continue
        if alive "$ip"; then echo "    略過 $ip:有裝置回應" >&2; continue; fi
        echo "$ip"; return 0
    done
    die "範圍 $NET.$s ~ $NET.$e 已經沒有可用的 IP"
}

check_ip() {
    local ip="$1" who o
    [ "${ip%.*}" = "$NET" ] || die "$ip 不在實驗室網段 $NET.0/24"
    o="$(last_octet "$ip")"
    [ "$o" -ge 1 ] && [ "$o" -le 254 ] || die "$ip 不能當主機位址"
    in_dynamic "$ip" && die "$ip 在 NAS DHCP 的動態範圍($RANGE_S ~ $RANGE_E)裡，保留 IP 要放在範圍外"
    if who="$(owner_of "$ip")"; then die "$ip 已經被用了:$who"; fi
    return 0
}

confirm() {
    [ "$YES" = 1 ] && return 0
    local ans
    { exec 4<>/dev/tty; } 2>/dev/null || die "沒有終端機可以確認;確定要做就加 --yes"
    printf '確定要修改嗎?[y/N] ' >&4
    read -r ans <&4 || true
    exec 4>&-
    [[ "$ans" =~ ^[Yy]$ ]] || die "已取消，沒有修改"
}

notify() {
    local msg="$1" pri="${2:-5}" ts host
    [ -n "${C[SYSLOG_HOST]:-}" ] || return 0
    ts="$(LC_ALL=C date '+%b %e %H:%M:%S')"; host="$(hostname -s 2>/dev/null || hostname)"
    msg="$(tr '\n\r' '  ' <<< "$msg")"
    if ! printf '<%s>%s %s add-host: %s\n' "$((8 + pri))" "$ts" "$host" "$msg" \
        | timeout 5 bash -c 'cat > "/dev/tcp/$0/$1"' "${C[SYSLOG_HOST]}" "${C[SYSLOG_PORT]}" 2>/dev/null; then
        warn "syslog 送不出去(${C[SYSLOG_HOST]}:${C[SYSLOG_PORT]})"
    fi
}

BK=""
backup() {
    mkdir -p "${C[BACKUP_DIR]}"; chmod 700 "${C[BACKUP_DIR]}"
    BK="${C[BACKUP_DIR]}/$(date +%Y%m%d-%H%M%S)-${ACTION}-${NAME}"
    BK="$BK-$$"
    mkdir -p "$BK"; chmod 700 "$BK"
    cp "$WORK/nm.conf" "$BK/nas-$(basename "${C[DHCP_CONF]}")"
    cp "$WORK/dhcpd.conf" "$BK/nas-$(basename "${C[DHCPD_CONF]}")"
    cp "$WORK/lab.hosts" "$BK/nas-$(basename "${C[DNS_HOSTS]}")"
    cp "$WORK/ssh.orig" "$BK/$(basename "${C[SSH_CONF]}")"
    [ -z "${C[HOSTS_LIST]}" ] || cp "$WORK/hl.orig" "$BK/$(basename "${C[HOSTS_LIST]}")"
    chmod 600 "$BK"/*
    log "備份:$BK"
    if [ "$ACTION" = rename ] && [ -n "${ADD_HOST_BACKUP_RECORD:-}" ]; then printf "%s\n" "$BK" >> "$ADD_HOST_BACKUP_RECORD"; fi
}

lock() {
    mkdir -p "${C[BACKUP_DIR]}"; chmod 700 "${C[BACKUP_DIR]}"
    exec 9>"${C[BACKUP_DIR]}/.lock"
    flock -n 9 || die "另一個 add-host 正在執行"
}

xml_field() {
    local v
    v="$(sed -n "s/.*<$2>\(.*\)<\/$2>.*/\1/p" <<< "$1" | head -n1)"
    v="${v#<![CDATA[}"; printf '%s' "${v%]]>}"
}
form_b64() { base64 -w0 | sed 's/+/%2B/g; s#/#%2F#g; s/=/%3D/g'; }

auth_request() {
    local pw="$1" code="${2:-}" body
    body="user=${NAS_USER}&pwd=$(printf '%s' "$pw" | form_b64)&remme=0&serviceKey=1"
    [ -z "$code" ] || body+="&security_code=${code}"
    qcurl 20 "${BASE}/cgi-bin/authLogin.cgi" "$body" || true
}

tty_read() {
    local prompt="$1" secret="$2" v
    { exec 3<>/dev/tty; } 2>/dev/null || return 1
    printf '%s' "$prompt" >&3
    if [ "$secret" = 1 ]; then read -rs v <&3 || true; printf '\n' >&3; else read -r v <&3 || true; fi
    exec 3>&-
    printf '%s' "$v"
}

login() {
    [ "${C[DHCP_MODE]}" = api ] || return 0
    [ -z "$SID" ] || return 0
    local pw resp code
    command -v curl >/dev/null || die "找不到 curl"
    BASE="${C[NAS_WEB]}"
    [ -n "$BASE" ] || BASE="$(ssh -G "${C[NAS_SSH]}" 2>/dev/null | awk '$1=="hostname"{print $2; exit}')"
    [[ "$BASE" =~ ^[A-Za-z0-9._:-]+$ ]] || die "NAS 網頁位址不正確:$BASE"
    BASE="https://$BASE"
    local typed
    NAS_USER="${C[NAS_USER]}"
    if typed="$(tty_read "NAS 帳號 [${NAS_USER}]: " 0)"; then
        [ -z "$typed" ] || NAS_USER="$typed"
    fi
    [ -n "$NAS_USER" ] || die "設定檔沒有 NAS_USER,也沒有終端機可以問"
    [[ "$NAS_USER" =~ ^[A-Za-z0-9._-]+$ ]] || die "NAS 管理員帳號不正確:$NAS_USER"
    if [ -n "$PW_FILE" ]; then
        pw="$(head -n1 "$PW_FILE")"
    else
        pw="$(tty_read "NAS ${NAS_USER} 的密碼: " 1)" || die "沒有密碼檔，也沒有終端機可以輸入密碼"
    fi
    [ -n "$pw" ] || die "密碼是空的"
    resp="$(auth_request "$pw")"
    [ -n "$resp" ] || die "連不到 ${BASE}(NAS 是自簽憑證時要在設定檔填 NAS_PIN 或 NAS_CACERT)"
    if [ "$(xml_field "$resp" authPassed)" != 1 ] && { [ "$(xml_field "$resp" need_2sv)" = 1 ] || [ "$(xml_field "$resp" need_2_step_verification)" = 1 ]; }; then
        code="$OTP"
        [ -n "$code" ] || code="$(tty_read '請輸入兩步驟驗證碼: ' 0)" || die "需要兩步驟驗證碼，不在終端機執行時請用 --otp-stdin"
        [[ "$code" =~ ^[0-9]{4,10}$ ]] || die "兩步驟驗證碼只能是數字"
        resp="$(auth_request "$pw" "$code")"
    fi
    pw=""
    [ "$(xml_field "$resp" authPassed)" = 1 ] || die "登入 NAS 失敗(${NAS_USER})"
    SID="$(xml_field "$resp" authSid)"
    [[ "$SID" =~ ^[A-Za-z0-9]+$ ]] || die "NAS 沒有回傳 session"
    [ "$(xml_field "$resp" isAdmin)" = 1 ] || die "${NAS_USER} 不是 NAS 管理員"
}

dhcpd_pid() { rssh "cat ${C[DHCPD_PID]}" 2>/dev/null | tr -dc '0-9' || true; }

dhcpd_running() {
    local pid
    pid="$(dhcpd_pid)"
    if [ -n "$pid" ] && rssh "tr '\\000' ' ' < /proc/$pid/cmdline" 2>/dev/null | grep -F -- "-cf ${C[DHCPD_CONF]}" | grep -q dhcpd; then return 0; fi
    rssh "ps w" 2>/dev/null | grep -F -- "-cf ${C[DHCPD_CONF]}" | grep -q dhcpd
}

source "$HERE/nas-dhcp-client.sh"

OLDPID=""
await_delete() {
    local result="$1" records
    log "刪除請求結果未明，繼續等候小幫手回報或舊保留消失"
    while :; do
        wait_result "cat $result"
        [ -z "$r" ] || return 0
        if fetch_to "${C[DHCP_CONF]}" "$WORK/current" &&
            ! cmp -s "$WORK/current" "$WORK/nm.conf" &&
            records="$("${PY[@]}" dhcp-parse "$WORK/current" "${C[DHCP_IF]}")" &&
            ! grep -Fxq "res|$NAME|$MAC|$IP" <<< "$records"; then
            return 0
        fi
        sleep 1
    done
}

helper_apply() {
    local act=add mac="$2" ip="$3" id timeout=""
    [ "$1" = POST ] || act=del
    if [ "$ACTION" = rename ] && [ "$act" = del ]; then timeout=await_delete; fi
    OLDPID="$(dhcpd_pid)"
    id="ah-$(date +%Y%m%d%H%M%S)-$$-$RANDOM"
    helper_request "${C[HELPER_DIR]}" "${C[HELPER_WAIT]}" "$id" "$act $NAME $mac $ip" yes "$timeout"
}

dhcp_apply() {
    local act="$1" mac="$2" ip="$3" resp issue r i rc out
    if [ "${C[DHCP_MODE]}" = helper ]; then helper_apply "$@"; return 0; fi
    login
    OLDPID="$(dhcpd_pid)"
    "${PY[@]}" combo-body "$act" "${C[DHCP_IF]}" "$NAME" "$mac" "$ip" > "$WORK/combo.json"
    resp="$(qcurl 60 "${BASE}/netmgr/api.fcgi/api/dhcpd/combo?sid=${SID}" "@$WORK/combo.json" application/json || true)"
    if [[ "$resp" == *"Bad Request"* || "$resp" == *"<h1>"* ]]; then
        die "NAS 拒絕這次 DHCP 請求(HTTP $(grep -o '[0-9][0-9][0-9]' <<< "$resp" | head -n1 || true)),沒有寫入"
    fi
    rc=0; issue="$("${PY[@]}" issue-no <<< "$resp")" || rc=$?
    case "$rc" in
        0) ;;
        3) die "NAS 拒絕這次 DHCP 設定:$issue" ;;
        *) warn "NAS 的回應看不懂，改用讀回設定檔確認"; return 0 ;;
    esac
    for ((i=0; i<30; i++)); do
        r="$(qcurl 10 "${BASE}/netmgr/api.fcgi/api/asd?sid=${SID}&issue_no=${issue}" || true)"
        rc=0; out="$("${PY[@]}" asd-result <<< "$r")" || rc=$?
        case "$rc" in
            0) return 0 ;;
            2) sleep 1 ;;
            4) warn "NAS 回報處理逾時，改用讀回設定檔確認"; return 0 ;;
            *) die "NAS 回報 DHCP 設定失敗:$out" ;;
        esac
    done
    warn "NAS 一直沒有回報結果，改用讀回設定檔確認"
}

fetch_to() { rssh "cat $1" > "$2.tmp" 2>/dev/null && mv "$2.tmp" "$2"; }

wait_dhcp() {
    local act="$1" mac="$2" ip="$3" i present out
    cp "$WORK/nm.conf" "$WORK/nm.after"
    for ((i=0; i<=WAITS; i++)); do
        if fetch_to "${C[DHCP_CONF]}" "$WORK/nm.after"; then
            present=0
            "${PY[@]}" dhcp-parse "$WORK/nm.after" "${C[DHCP_IF]}" 2>/dev/null | grep -qxF "res|${NAME}|${mac}|${ip}" && present=1
            if { [ "$act" != remove ] && [ "$present" = 1 ]; } || { [ "$act" = remove ] && [ "$present" = 0 ]; }; then break; fi
        fi
        [ "$i" -lt "$WAITS" ] && sleep 1
    done
    if ! out="$("${PY[@]}" dhcp-check "$WORK/nm.conf" "$WORK/nm.after" "${C[DHCP_IF]}" "$act" "$NAME" "$mac" "$ip")"; then
        die "NAS 的 DHCP 設定和預期不同(備份在 $BK):"$'\n'"$out"
    fi
    [[ "$act" != rename:* ]] || act=add
    verify_dhcpd "$act" "$mac" "$ip" 1
}

verify_dhcpd() {
    local act="$1" mac="$2" ip="$3" changed="${4:-0}" i ok=0 pid perms
    for ((i=0; i<=WAITS; i++)); do
        if fetch_to "${C[DHCPD_CONF]}" "$WORK/dhcpd.after"; then
            if [ "$act" = add ]; then
                "${PY[@]}" dhcpd-has "$WORK/dhcpd.after" exact "$NAME" "$mac" "$ip" && { ok=1; break; }
            else
                "${PY[@]}" dhcpd-has "$WORK/dhcpd.after" any "$NAME" "$mac" "$ip" >/dev/null || { ok=1; break; }
            fi
        fi
        [ "$changed" = 1 ] || break
        [ "$i" -lt "$WAITS" ] && sleep 1
    done
    if [ "$ok" != 1 ]; then
        if [ "$act" = add ]; then die "${C[DHCPD_CONF]} 裡沒有 $NAME 的 host 區塊(NAS 沒有產生 dhcpd 設定)"; fi
        die "${C[DHCPD_CONF]} 裡還有 $NAME 的設定"
    fi
    rssh "${C[DHCPD_BIN]} -t -cf ${C[DHCPD_CONF]} >/dev/null 2>&1" || die "NAS 的 dhcpd 設定檢查沒過(${C[DHCPD_CONF]})"
    ok=0
    for ((i=0; i<=WAITS; i++)); do
        if dhcpd_running; then ok=1; break; fi
        [ "$i" -lt "$WAITS" ] && sleep 1
    done
    [ "$ok" = 1 ] || die "NAS 上 ${C[DHCP_IF]} 的 dhcpd 沒有在跑"
    if [ "$changed" = 1 ] && [ -n "$OLDPID" ]; then
        pid="$(dhcpd_pid)"
        [ "$pid" != "$OLDPID" ] || warn "NAS 的 dhcpd 行程沒有換(還是 $OLDPID),新設定可能還沒載入"
    fi
    perms="$(rssh "stat -c '%a %n' ${C[DHCP_CONF]} ${C[DHCPD_CONF]}" 2>/dev/null || true)"
    while read -r p f; do
        [ -n "$p" ] || continue
        [ $((8#$p & 2)) -eq 0 ] || warn "寫入後確認檔案權限:$f"
    done <<< "$perms"
    if [ "$act" = add ]; then log "DHCP 保留已確認:$NAME $mac $ip"; else log "DHCP 已確認沒有 $NAME"; fi
}

dhcpd_precheck() {
    "${PY[@]}" dhcpd-candidate "$WORK/dhcpd.conf" "$NAME" "$MAC" "$IP" > "$WORK/cand.conf" || die "沒辦法產生 dhcpd 的檢查用設定"
    rssh "t=\$(mktemp) && cat > \$t && ${C[DHCPD_BIN]} -t -cf \$t >/dev/null 2>&1; r=\$?; rm -f \$t; exit \$r" < "$WORK/cand.conf" \
        || die "加上 $NAME 之後 dhcpd 設定檢查沒過，沒有送出(NAS 上 ${C[DHCPD_BIN]} -t)"
    log "dhcpd 設定檢查通過(加上 $NAME 之後)"
}

put_dns() {
    local f="${C[DNS_HOSTS]}" n old rc=0
    n="$(wc -c < "$1")"
    old="$(sha256sum < "$WORK/lab.hosts" | cut -d' ' -f1)"
    rssh "f=$f; l=\"\$f.add-host.lock\"; i=0
while ! mkdir \"\$l\" 2>/dev/null; do i=\$((i+1)); [ \$i -lt 30 ] || exit 3; sleep 1; done
trap 'rmdir \"\$l\"' EXIT
t=\$(mktemp \"\$f.add-host.XXXXXX\") || exit 1
if ! cat > \"\$t\" || [ \"\$(wc -c < \"\$t\")\" -ne $n ]; then rm -f \"\$t\"; exit 1; fi
if [ \"\$(sha256sum < \"\$f\" | cut -d' ' -f1)\" != $old ]; then rm -f \"\$t\"; exit 4; fi
chmod \"\$(stat -c %a \"\$f\")\" \"\$t\" && mv -f \"\$t\" \"\$f\" || { rm -f \"\$t\"; exit 1; }" < "$1" || rc=$?
    case "$rc" in
        0) ;;
        3) die "NAS 的 $f 被鎖住($f.add-host.lock),可能有另一個 add-host 正在改;確定沒有人在跑就刪掉這個資料夾再重跑" ;;
        4) die "NAS 的 $f 在等待期間被別人改過，沒有寫入;前面的步驟已完成，請重跑 add-host 補完" ;;
        *) die "寫不進 NAS 的 $f(沒有改動)" ;;
    esac
}

write_local() {
    local src="$1" dst="$2" orig="$3" real tmp
    real="$(readlink -f -- "$dst")" && [ -f "$real" ] || die "找不到 $dst 實際指向的檔案"
    cmp -s "$real" "$orig" || die "$dst 在等待期間被改過，沒有寫入;前面的步驟已完成，請重跑 add-host 補完"
    tmp="$(mktemp "$(dirname -- "$real")/.$(basename -- "$real").add-host.XXXXXX")" || die "沒辦法在 $(dirname -- "$real") 建立暫存檔"
    if cat "$src" > "$tmp" && chmod "$(stat -c %a "$real")" "$tmp" && mv -f "$tmp" "$real"; then return 0; fi
    rm -f "$tmp"
    die "寫不進 $dst"
}

recheck() {
    local f
    for f in DHCP_CONF:nm.conf DHCPD_CONF:dhcpd.conf DNS_HOSTS:lab.hosts; do
        fetch_to "${C[${f%%:*}]}" "$WORK/re.${f#*:}" || die "讀不到 NAS 的 ${C[${f%%:*}]}"
        cmp -s "$WORK/re.${f#*:}" "$WORK/${f#*:}" || die "NAS 的 ${C[${f%%:*}]} 在確認期間被改過，沒有修改;請重跑"
    done
    cmp -s "${C[SSH_CONF]}" "$WORK/ssh.orig" || die "${C[SSH_CONF]} 在確認期間被改過，沒有修改;請重跑"
    [ -z "${C[HOSTS_LIST]}" ] || cmp -s "${C[HOSTS_LIST]}" "$WORK/hl.orig" || die "${C[HOSTS_LIST]} 在確認期間被改過，沒有修改;請重跑"
}

list_target() { awk -v n="$1" '$1==n{print $2; exit}' "$WORK/hl.orig"; }

list_add() {
    local t
    cp "$WORK/hl.orig" "$WORK/hl.new"
    [ -n "${C[HOSTS_LIST]}" ] || return 0
    t="$(list_target "$NAME")"
    if [ -z "$t" ]; then
        if [ -s "$WORK/hl.new" ] && [ -n "$(tail -c1 "$WORK/hl.new")" ]; then echo >> "$WORK/hl.new"; fi
        echo "$NAME ${C[SSH_PREFIX]}.$NAME" >> "$WORK/hl.new"
    elif [ "$t" != "${C[SSH_PREFIX]}.$NAME" ]; then
        die "主機清單 ${C[HOSTS_LIST]} 已經有 $NAME,但 ssh 目標是 $t(不是 ${C[SSH_PREFIX]}.$NAME);請手動確認"
    fi
}

list_remove() {
    if [ -n "${C[HOSTS_LIST]}" ]; then awk -v n="$NAME" '$1!=n' "$WORK/hl.orig" > "$WORK/hl.new"
    else cp "$WORK/hl.orig" "$WORK/hl.new"; fi
}

check_list() {
    [ -n "${C[HOSTS_LIST]}" ] || return 0
    local t
    t="$(awk -v n="$NAME" '$1==n{print $2; exit}' "${C[HOSTS_LIST]}")"
    if [ "$1" = present ]; then
        [ "$t" = "${C[SSH_PREFIX]}.$NAME" ] && { log "主機清單已確認:$NAME ${C[SSH_PREFIX]}.$NAME"; return 0; }
        FAILS+=("主機清單:${C[HOSTS_LIST]} 裡 $NAME 的 ssh 目標是「${t:-沒有}」")
    else
        [ -z "$t" ] && { log "主機清單已確認沒有 $NAME"; return 0; }
        FAILS+=("主機清單:${C[HOSTS_LIST]} 還有 $NAME")
    fi
}

alias_absent() {
    local out
    out="$(dig +time=2 +tries=1 "@${C[DNS_SERVER]}" "$WNAME" A 2>/dev/null || true)"
    ALIAS_ST="$(grep -o 'status: [A-Z]*' <<< "$out" | head -n1 || true)"
    [[ "$ALIAS_ST" == "status: NXDOMAIN" || "$ALIAS_ST" == "status: NOERROR" ]] && ! grep -q 'ANSWER: [1-9]' <<< "$out"
}

ptr_ok() {
    [ -n "$1" ] || return 0
    local out
    out="$(dig +time=2 +tries=1 "@${C[DNS_SERVER]}" -x "$1" 2>/dev/null || true)"
    PTR_ST="$(grep -o 'status: [A-Z]*' <<< "$out" | head -n1 || true)"
    if awk '$4=="PTR"{print $5}' <<< "$out" | grep -xF "$FQDN." >/dev/null; then PTR_ST="$FQDN."; fi
    [[ "$PTR_ST" == "status: NXDOMAIN" || "$PTR_ST" == "status: NOERROR" ]]
}

wait_dns() {
    local want="$1" ip="$2" i a a2 r st expect="$2" settle=0
    [ "$want" = present ] || expect=""
    if has dns; then
        for ((i=0; i<=WAITS; i++)); do
            a="$(dig +short +time=2 +tries=1 "@${C[DNS_SERVER]}" "$FQDN" A 2>/dev/null | sort -u | paste -sd, - || true)"
            [ "$a" != "$expect" ] || break
            [ "$i" -lt "$WAITS" ] && sleep 1
        done
        settle=$((WAITS < 11 ? WAITS : 11))
        sleep "$settle"
    fi
    for ((i=0; i<=WAITS; i++)); do
        a="$(dig +short +time=2 +tries=1 "@${C[DNS_SERVER]}" "$FQDN" A 2>/dev/null | sort -u | paste -sd, - || true)"
        a2="$(dig +short +time=2 +tries=1 "@${C[DNS_SERVER]}" "$WNAME" A 2>/dev/null | sort -u | paste -sd, - || true)"
        r=""; [ -z "$ip" ] || r="$(dig +short +time=2 +tries=1 "@${C[DNS_SERVER]}" -x "$ip" 2>/dev/null || true)"
        if [ "$want" = present ]; then
            [ "$a" = "$ip" ] && [ "$a2" = "$ip" ] && grep -qxF "$FQDN." <<< "$r" && { log "DNS 已確認:$FQDN、$WNAME -> $ip,$ip -> $FQDN"; return 0; }
        else
            st="$(dig +time=2 +tries=1 "@${C[DNS_SERVER]}" "$FQDN" A 2>/dev/null | grep -o 'status: [A-Z]*' | head -n1 || true)"
            [ "$st" = "status: NXDOMAIN" ] && [ -z "$a2" ] && alias_absent && ! grep -qxF "$FQDN." <<< "$r" && ptr_ok "$ip" && { log "DNS 已確認查不到 $FQDN、$WNAME"; return 0; }
        fi
        [ "$i" -lt "$WAITS" ] && sleep 1
    done
    if [ "$want" = present ] && [ "$a" = "$ip" ] && [ -z "$a2" ] && grep -qxF "$FQDN." <<< "$r" \
        && alias_absent \
        && fetch_to "${C[DNS_HOSTS]}" "$WORK/lab.hosts.dns" && pairs "$WORK/lab.hosts.dns" > "$WORK/dns.now" \
        && ips_of "$WNAME" "$WORK/dns.now" | grep -qxF "$ip"; then
        warn "NAS DNS 查得到 $FQDN,但 $WNAME 還查不到;${C[DNS_HOSTS]} 已經有這一筆,可能是 DNS 快取(最多 5 分鐘)。超過 5 分鐘還查不到,檢查 Corefile 的 . 區塊有沒有讀 ${C[DNS_HOSTS]##*/}"
        return 0
    fi
    if [ "$want" = absent ] && [ "$st" = "status: NXDOMAIN" ] && [ -n "$ip" ] && [ "$a2" = "$ip" ] && ! grep -qxF "$FQDN." <<< "$r" && ptr_ok "$ip" \
        && fetch_to "${C[DNS_HOSTS]}" "$WORK/lab.hosts.dns" && pairs "$WORK/lab.hosts.dns" > "$WORK/dns.now" \
        && [ -z "$(ips_of "$WNAME" "$WORK/dns.now")" ]; then
        warn "NAS DNS 已拿掉 $FQDN,但 $WNAME 還回「$a2」;${C[DNS_HOSTS]} 已經沒有這一筆,是 DNS 快取還沒過期"
        return 0
    fi
    [ -n "$a2" ] || alias_absent || a2="$ALIAS_ST"
    [ "$want" = present ] || [ -n "$r" ] || ptr_ok "$ip" || r="$PTR_ST"
    FAILS+=("DNS:${C[DNS_SERVER]} 查 $FQDN 得到「${a:-空}${st:+,$st}」,查 $WNAME 得到「${a2:-空}」,反查 ${ip:-無} 得到「${r:-空}」")
}

wait_hosts() {
    local want="$1" ip="$2" i got
    for ((i=0; i<=WAITS; i++)); do
        got="$(getent hosts "$WNAME" 2>/dev/null | awk '{print $1}' | sort -u | paste -sd, - || true)"
        if [ "$want" = present ]; then [ "$got" = "$ip" ] && { log "這台電腦查得到 $WNAME -> $ip"; return 0; }
        else [ -z "$got" ] && { log "這台電腦已確認查不到 $WNAME"; return 0; }; fi
        [ "$i" -lt "$WAITS" ] && sleep 1
    done
    if [ "$want" = present ] && [ -n "$got" ]; then FAILS+=("這台電腦查 $WNAME 得到「$got」,不是 $ip"); return 0; fi
    if [ "$want" = absent ] && [ "$got" != "$ip" ]; then FAILS+=("這台電腦查 $WNAME 還得到「$got」"); return 0; fi
    warn "這台電腦查 $WNAME 得到「${got:-空}」;NAS DNS 已更新,可能是 DNS 快取(最多 5 分鐘)還沒更新"
}

ssh_ids() { awk '$1=="identityfile"{$1=""; sub(/^ /,""); printf "%s%s", (n++ ? "," : ""), $0}' <<< "$1"; }

ssh_val() { awk -v k="$1" '$1==k{$1=""; sub(/^ /,""); print; exit}' <<< "$2"; }

check_ssh() {
    local want="$1" g l
    if [ "$want" = present ]; then
        g="$(ssh -G "$NAME" 2>&1)" || { FAILS+=("ssh:ssh -G $NAME 失敗:$g"); return 0; }
        [ "$(ssh_val hostkeyalias "$g")" = "$WNAME" ] || { FAILS+=("ssh:ssh -G $NAME 的 hostkeyalias 不是 $WNAME"); return 0; }
        l="$(ssh -G "${C[SSH_PREFIX]}.$NAME" 2>&1)" || { FAILS+=("ssh:ssh -G ${C[SSH_PREFIX]}.$NAME 失敗:$l"); return 0; }
        if [ "$(ssh_val user "$g")" != "$(ssh_val user "$l")" ]; then
            warn "ssh 的 $NAME 和 ${C[SSH_PREFIX]}.$NAME 帳號不同($(ssh_val user "$g") / $(ssh_val user "$l")),請確認"
        fi
        if [ "$(ssh_ids "$g")" != "$(ssh_ids "$l")" ]; then
            FAILS+=("ssh:$NAME 和 ${C[SSH_PREFIX]}.$NAME 金鑰不同($(ssh_ids "$g") / $(ssh_ids "$l")),檢查 Match 規則有沒有涵蓋 $NAME、順序對不對")
            return 0
        fi
        log "ssh 設定已確認:$NAME(user $(ssh_val user "$g"),hostkeyalias $WNAME)"
    else
        g="$(ssh -G "$NAME" 2>&1)" || { FAILS+=("ssh:ssh -G 讀不懂設定檔:$g"); return 0; }
        [ "$(ssh_val hostkeyalias "$g")" != "$WNAME" ] || { FAILS+=("ssh:$NAME 還有 hostkeyalias $WNAME"); return 0; }
        if l="$("${PY[@]}" ssh-listed "${C[SSH_CONF]}" "${C[SSH_PREFIX]}" "${C[HOSTS_PREFIX]}" "$NAME" 2>/dev/null)"; then FAILS+=("ssh:Match 規則還有 $NAME:$l"); return 0; fi
        log "ssh 設定已確認沒有 $NAME"
    fi
}

report_fails() {
    [ ${#FAILS[@]} -gt 0 ] || return 0
    printf '驗證沒過:\n' >&2; printf '  - %s\n' "${FAILS[@]}" >&2
    die "$1"
}

has() { [[ " ${NEED[*]} " == *" $1 "* ]]; }

if [ ${#MULTI[@]} -gt 0 ]; then
    sub=(--config "$CONFIG" --yes)
    [ "$DRY" = 0 ] || sub+=(--dry-run)
    log "一次處理 $(( ${#MULTI[@]} / 2 )) 台，依序挑 IP:"
    for ((i=0; i<${#MULTI[@]}; i+=2)); do echo "  - ${MULTI[i]} ${MULTI[i+1]}"; done
    if [ "$DRY" = 1 ]; then
        log "--dry-run 是各台分開預覽，還沒寫入前面那台，所以 IP 可能相同;實際執行時會依序拿下一個空的號碼"
    else
        confirm
        login
    fi
    for ((i=0; i<${#MULTI[@]}; i+=2)); do
        echo
        log "[$(( i / 2 + 1 ))/$(( ${#MULTI[@]} / 2 ))] ${MULTI[i]}"
        rc=0
        if [ -n "$SID" ]; then
            ADD_HOST_SESSION_FD=6 bash "$0" add "${MULTI[i]}" "${MULTI[i+1]}" "${sub[@]}" 6< <(printf '%s\n%s\n%s\n' "$SID" "$BASE" "$NAS_USER") || rc=$?
        else
            bash "$0" add "${MULTI[i]}" "${MULTI[i+1]}" "${sub[@]}" || rc=$?
        fi
        [ "$rc" = 0 ] || { echo "錯誤:${MULTI[i]} 沒有完成，後面的主機沒有處理" >&2; exit 1; }
    done
    log "全部完成"
    exit 0
fi

rename_state() {
    local action="$1"
    shift
    python3 "$HERE/rename_state.py" "$action" "${C[BACKUP_DIR]}/rename-host/$old-$NEW.state" "$old" "$NEW" \
        "${RENAME_HOSTID:-}" "${C[SSH_CONF]}" "${C[SSH_PREFIX]}" "${C[DOMAIN]}" "$@"
}

if [ "$ACTION" = rename ]; then
    old="$NAME"
    rename_state preflight
elif [ "$DRY" = 0 ]; then
    lock
fi
fetch_nas
parse_dhcp
cp "${C[SSH_CONF]}" "$WORK/ssh.orig"
if [ -n "${C[HOSTS_LIST]}" ]; then cp "${C[HOSTS_LIST]}" "$WORK/hl.orig"; else : > "$WORK/hl.orig"; fi
pairs "$WORK/lab.hosts" > "$WORK/dns.pairs"
FAILS=()
NEED=()

rename_request() (
    NAME="$2"
    STARTED=0
    dhcp_apply "$1" "$MAC" "$IP"
)

rename_dhcp() {
    local rejected=0 response previous="$NAME" failure=""
    OLDPID="$(dhcpd_pid)"
    if res_by 0 "$NEW" >/dev/null; then
        rename_state running
        rename_request DELETE "$NAME" || die "刪除 $NAME 失敗"
        return
    fi
    if ! response="$(rename_request POST "$NEW" 2>&1)"; then
        if [ "${C[DHCP_MODE]}" = helper ]; then
            [[ "$response" == *"已經保留給別的項目($NAME $MAC $IP)"* ]] || die "$response"
        else
            [[ "$response" == *"DHCP 設定:duplicate MAC" || "$response" == *"DHCP 設定失敗:duplicate MAC" ]] || die "$response"
        fi
        rejected=1
    fi
    fetch_to "${C[DHCP_CONF]}" "$WORK/current" || die "無法確認 DHCP 狀態"
    if "${PY[@]}" dhcp-check "$WORK/nm.conf" "$WORK/current" "${C[DHCP_IF]}" "rename:$NAME" "$NEW" "$MAC" "$IP" >/dev/null; then
        return
    fi
    if [ "$rejected" = 1 ]; then
        cmp -s "$WORK/current" "$WORK/nm.conf" || die "DHCP 保留已改變，停止刪除"
    else
        "${PY[@]}" dhcp-check "$WORK/nm.conf" "$WORK/current" "${C[DHCP_IF]}" add "$NEW" "$MAC" "$IP" || die "DHCP 狀態不符"
    fi
    rename_state running
    if ! rename_request DELETE "$NAME"; then
        if fetch_to "${C[DHCP_CONF]}" "$WORK/current" && cmp -s "$WORK/current" "$WORK/nm.conf"; then
            die "刪除 $NAME 失敗，原保留仍在"
        fi
        failure="刪除 $NAME 未確認成功"
    elif ! fetch_to "${C[DHCP_CONF]}" "$WORK/current"; then
        failure="無法讀回 DHCP"
    elif "${PY[@]}" dhcp-check "$WORK/nm.conf" "$WORK/current" "${C[DHCP_IF]}" "rename:$NAME" "$NEW" "$MAC" "$IP" >/dev/null; then
        return
    elif ! "${PY[@]}" dhcp-check "$WORK/nm.conf" "$WORK/current" "${C[DHCP_IF]}" remove "$NAME" "$MAC" "$IP"; then
        failure="刪除後 DHCP 狀態不符"
    else
        rename_add "rename:$previous"
        return
    fi
    restore_old "$failure"
}

restore_old() {
    rename_request POST "$NAME" || die "$1，還原 $NAME 也失敗，備份:$BK"
    wait_dhcp add "$MAC" "$IP"
    die "$1，已加回 $NAME"
}

rename_add() {
    if ! (rename_request POST "$NEW" && NAME="$NEW" wait_dhcp "$1" "$MAC" "$IP"); then
        if fetch_to "${C[DHCP_CONF]}" "$WORK/current" &&
            "${PY[@]}" dhcp-parse "$WORK/current" "${C[DHCP_IF]}" | grep -Fxq "res|$NEW|$MAC|$IP"; then
            die "新增 $NEW 驗證失敗，保留已存在，備份:$BK"
        fi
        restore_old "新增 $NEW 失敗"
    fi
    DHCP_VERIFIED=1
}

rename_host() {
    local row="" kind base old="$NAME" current saved
    DHCP_VERIFIED=0
    if row="$(res_by 0 "$NAME")"; then
        if res_by 0 "$NEW" >/dev/null; then
            [ "$(res_by 0 "$NEW")" = "$NEW|${row#*|}" ] || die "$NEW 已有 DHCP 保留"
            [ -f "${C[BACKUP_DIR]}/rename-host/$old-$NEW.state" ] || die "$NEW 已有 DHCP 保留，缺少改名狀態檔"
            [ "${C[DHCP_MODE]}" = api ] || die "DHCP 小幫手無法自動刪除並存的舊名，請核對 MAC/IP 後手動處理"
        fi
        NEED+=(dhcp)
    else
        row="$(res_by 0 "$NEW" || true)"
    fi
    IFS='|' read -r current MAC IP <<< "$row"
    saved="$(rename_state read "$current" "$MAC" "$IP")" || die "無法確認 DHCP 改名身分"
    if [ -z "$current" ]; then
        read -r MAC IP <<< "$saved"
        if res_by 1 "$MAC" >/dev/null || res_by 2 "$IP" >/dev/null; then die "MAC 或 IP 已被使用"; fi
        NEED+=(dhcp)
    fi
    helper_ip_ok "$IP" || die "$WHY"
    python3 "$HERE/rename_state.py" dns-preflight "${C[DNS_SERVER]}" "$NEW" "${C[DOMAIN]}" "${C[HOSTS_PREFIX]}" "$IP" || die "NAS DNS 預檢失敗"
    [ "$DRY" = 1 ] || lock
    for kind in dns hosts ssh list; do
        case "$kind" in
            dns) base=lab.hosts ;;
            hosts) base=ws.orig ;;
            ssh) base=ssh.orig ;;
            list) base=hl.orig ;;
        esac
        "${PY[@]}" rename "$kind" "$WORK/$base" "$NAME" "$NEW" "$IP" "${C[DOMAIN]}" "${C[HOSTS_PREFIX]}" "${C[SSH_PREFIX]}" > "$WORK/$kind.new" || die "無法改名 $kind"
        cmp -s "$WORK/$base" "$WORK/$kind.new" || NEED+=("$kind")
    done
    if [ "$saved" = done ] && [ "${#NEED[@]}" -gt 0 ]; then die "已完成的改名與現況不符"; fi
    log "$NAME -> $NEW ($MAC $IP) 需要修改:${NEED[*]}"
    [ "$DRY" = 0 ] || return 0
    if [ "${#NEED[@]}" -gt 0 ]; then
        if has dhcp; then login; fi
        confirm
        recheck
        rename_state init "$current" "$MAC" "$IP" >/dev/null
        STARTED=1
        backup
        if has dhcp; then
            if [ -z "$current" ]; then
                OLDPID="$(dhcpd_pid)"
                rename_add add
            else
                rename_dhcp
            fi
        fi
    fi
    NAME="$NEW"
    if has dhcp; then
        [ "${DHCP_VERIFIED:-0}" = 1 ] || wait_dhcp "rename:$old" "$MAC" "$IP"
    else
        verify_dhcpd add "$MAC" "$IP"
    fi
    rename_state dhcp
    if has dns; then put_dns "$WORK/dns.new"; fi
    if has hosts; then write_local "$WORK/hosts.new" "${C[HOSTS_FILE]}" "$WORK/ws.orig"; fi
    if has list; then write_local "$WORK/list.new" "${C[HOSTS_LIST]}" "$WORK/hl.orig"; fi
    wait_dns absent "$IP"
    FQDN="$NEW.${C[DOMAIN]}"
    wait_dns present "$IP"
    if [ -e "${C[HOSTS_FILE]}" ] && grep -Fq "${C[HOSTS_PREFIX]}.$NEW" "$WORK/hosts.new"; then
        WNAME="${C[HOSTS_PREFIX]}.$NEW"
        wait_hosts present "$IP"
    fi
    if awk -v n="$NEW" '$1==n{found=1} END{exit !found}' "$WORK/list.new"; then check_list present; fi
    report_fails "$old -> $NEW 驗證失敗"
    rename_state dns
    if has ssh; then write_local "$WORK/ssh.new" "${C[SSH_CONF]}" "$WORK/ssh.orig"; fi
    if ! rename_state ssh; then
        if has ssh; then write_local "$WORK/ssh.orig" "${C[SSH_CONF]}" "$WORK/ssh.new"; fi
        die "ssh -G 驗證失敗"
    fi
    notify "rename $old -> $NEW $MAC $IP 完成"
}

if [ "$ACTION" = rename ]; then
    rename_host
    exit 0
fi

if [ "$ACTION" = add ]; then
    IP=""; SRC=""; HAVE_DHCP=0
    if r="$(res_by 0 "$NAME")"; then
        IFS='|' read -r _ m i <<< "$r"
        [ "$m" = "$MAC" ] || die "名稱 $NAME 在 DHCP 已經保留給 MAC $m($i),不是 $MAC;要換 MAC 請先 remove"
        IP="$i"; SRC="沿用 DHCP 既有的保留"; HAVE_DHCP=1
    fi
    if r="$(res_by 1 "$MAC")"; then
        IFS='|' read -r nn _ i <<< "$r"
        [ "$nn" = "$NAME" ] || die "MAC $MAC 在 DHCP 已經保留給 $nn($i)"
    fi
    for key in "$FQDN" "$WNAME"; do
        for i in $(ips_of "$key" "$WORK/dns.pairs"); do
            if [ -n "$IP" ] && [ "$i" != "$IP" ]; then die "$key 已經是 $i,和 $IP 不同;請先 remove 再加"; fi
            [ -n "$IP" ] || { IP="$i"; SRC="沿用 $key 既有的 IP"; }
        done
    done
    if [ -n "$IP_ARG" ]; then
        [ -z "$IP" ] || [ "$IP" = "$IP_ARG" ] || die "$NAME 已經是 $IP,和 --ip $IP_ARG 不同;要換 IP 請先 remove"
        if [ -z "$IP" ]; then
            IP="$IP_ARG"; SRC="--ip 指定"
            if [ "${C[DHCP_MODE]}" = api ] && excluded "$IP"; then warn "$IP 在設定檔的排除清單(EXCLUDE),因為是 --ip 指定，照樣使用"; fi
        fi
    fi
    if [ -z "$IP" ]; then
        IP="$(pick_ip)"; SRC="自動選出"
    fi
    if [ "$HAVE_DHCP" = 0 ]; then helper_ip_ok "$IP" || die "$WHY"; fi
    check_ip "$IP"
    if [ "$HAVE_DHCP" = 0 ] && [ "$SRC" != "自動選出" ] && alive "$IP"; then
        [ "$SEEN_MAC" = "$MAC" ] || die "$IP 有別的裝置在用(${SEEN_MAC:-ping 有回應})"
    fi

    [ "$HAVE_DHCP" = 1 ] || NEED+=(dhcp)
    "${PY[@]}" dns-insert "$WORK/lab.hosts" "$IP" "$FQDN" "$WNAME" > "$WORK/lab.hosts.new"
    cmp -s "$WORK/lab.hosts" "$WORK/lab.hosts.new" || NEED+=(dns)
    "${PY[@]}" ssh-add "$WORK/ssh.orig" "${C[SSH_PREFIX]}" "${C[HOSTS_PREFIX]}" "$NAME" > "$WORK/ssh.new" || die "ssh 設定沒辦法自動加入(見上面的訊息)"
    cmp -s "$WORK/ssh.orig" "$WORK/ssh.new" || NEED+=(ssh)
    list_add
    cmp -s "$WORK/hl.orig" "$WORK/hl.new" || NEED+=(list)

    echo "名稱:$NAME($FQDN)"
    echo "MAC:$MAC"
    echo "IP:$IP($SRC)"
    if [ ${#NEED[@]} -eq 0 ]; then
        if [ "$DRY" = 1 ]; then log "$NAME 每個地方都已經有了，沒有要改的(--dry-run 不做驗證)"; exit 0; fi
        verify_dhcpd add "$MAC" "$IP"
        wait_dns present "$IP"; wait_hosts present "$IP"; check_ssh present; check_list present
        report_fails "$NAME 每個地方都有設定，但驗證沒過"
        log "$NAME 每個地方都已經設定好並驗證過，沒有變更"
        exit 0
    fi
    echo "要做的事:"
    for s in "${NEED[@]}"; do
        case "$s" in
            dhcp)  echo "  - NAS DHCP 保留($NAME $MAC -> $IP)" ;;
            dns)   echo "  - NAS DNS ${C[DNS_HOSTS]}:$IP $FQDN $WNAME" ;;
            ssh)   echo "  - 這台電腦的 ${C[SSH_CONF]}:Host ${C[SSH_PREFIX]}.$NAME、Host $NAME(HostKeyAlias $WNAME)" ;;
            list)  echo "  - 主機清單 ${C[HOSTS_LIST]} 加一行:$NAME ${C[SSH_PREFIX]}.$NAME" ;;
        esac
    done
    if [ "$DRY" = 1 ]; then log "--dry-run:沒有修改"; exit 0; fi
    [ "$HAVE_DHCP" = 0 ] || verify_dhcpd add "$MAC" "$IP"
    if has dhcp; then dhcpd_precheck; login; fi
    confirm
    recheck
    STARTED=1
    backup
    if has dhcp; then dhcp_apply POST "$MAC" "$IP"; wait_dhcp add "$MAC" "$IP"; fi
    if has dns; then put_dns "$WORK/lab.hosts.new"; log "NAS DNS 已寫入"; fi
    if has ssh; then write_local "$WORK/ssh.new" "${C[SSH_CONF]}" "$WORK/ssh.orig"; log "ssh 設定已寫入"; fi
    if has list; then write_local "$WORK/hl.new" "${C[HOSTS_LIST]}" "$WORK/hl.orig"; log "主機清單已寫入"; fi
    wait_dns present "$IP"
    wait_hosts present "$IP"
    check_ssh present
    check_list present
    report_fails "add $NAME $MAC $IP 已寫入，但驗證沒過(備份在 $BK)"
    notify "add $NAME $MAC $IP 完成(${NEED[*]})"
    log "完成:$NAME $MAC $IP。主機重新取得 IP(重開機或重新連線)後就會用這個位址"
    exit 0
fi

M=""; RIP=""
if r="$(res_by 0 "$NAME")"; then IFS='|' read -r _ M RIP <<< "$r"; fi
IPS="$( { [ -z "$RIP" ] || echo "$RIP"; ips_of "$FQDN" "$WORK/dns.pairs"; ips_of "$WNAME" "$WORK/dns.pairs"; } | sort -u)"
[ "$(grep -c . <<< "$IPS")" -le 1 ] || die "$NAME 在不同地方的 IP 不一樣($(tr '\n' ' ' <<< "$IPS")),請手動確認"
IP="$(head -n1 <<< "$IPS")"
if [ -n "$IP" ]; then
    for u in "${USED_FIXED[@]}" "${C[DNS_SERVER]}"; do [ "$u" != "$IP" ] || die "$NAME($IP)是 NAS 或閘道這類基礎設施，不能用這支腳本移除"; done
fi
nas_web="${C[NAS_WEB]}"; nas_web="${nas_web%:*}"
for u in "${C[NAS_SSH]##*@}" "$nas_web"; do
    [ -n "$u" ] || continue
    case "$u" in "$NAME"|"$FQDN"|"$WNAME"|"${C[SSH_PREFIX]}.$NAME") die "$NAME 是連 NAS 用的基礎設施名稱，不能用這支腳本移除" ;; esac
done
"${PY[@]}" dns-remove "$WORK/lab.hosts" "$FQDN" "$WNAME" > "$WORK/lab.hosts.new" || die "NAS DNS 沒辦法自動拿掉 $FQDN"
"${PY[@]}" ssh-remove "$WORK/ssh.orig" "${C[SSH_PREFIX]}" "${C[HOSTS_PREFIX]}" "$NAME" > "$WORK/ssh.new" || die "ssh 設定沒辦法自動拿掉 $NAME"
[ -n "$M" ] && NEED+=(dhcp)
cmp -s "$WORK/lab.hosts" "$WORK/lab.hosts.new" || NEED+=(dns)
cmp -s "$WORK/ssh.orig" "$WORK/ssh.new" || NEED+=(ssh)
list_remove
cmp -s "$WORK/hl.orig" "$WORK/hl.new" || NEED+=(list)
if [ ${#NEED[@]} -eq 0 ]; then
    if [ "$DRY" = 1 ]; then log "沒有 $NAME 的設定，沒有變更"; exit 0; fi
    verify_dhcpd remove "" "$IP"
    wait_dns absent "$IP"; wait_hosts absent "$IP"; check_ssh absent; check_list absent
    report_fails "$NAME 已經沒有設定，但驗證沒過"
    log "沒有 $NAME 的設定，沒有變更"
    exit 0
fi
echo "名稱:$NAME($FQDN)"
echo "IP:${IP:-無}  MAC:${M:-無}"
echo "要拿掉:"
for s in "${NEED[@]}"; do
    case "$s" in
        dhcp)  echo "  - NAS DHCP 保留($NAME $M $RIP)" ;;
        dns)   echo "  - NAS DNS ${C[DNS_HOSTS]} 的 $FQDN $WNAME" ;;
        ssh)   echo "  - 這台電腦的 ${C[SSH_CONF]} 的 $NAME" ;;
        list)  echo "  - 主機清單 ${C[HOSTS_LIST]} 的 $NAME" ;;
    esac
done
if [ "$DRY" = 1 ]; then log "--dry-run:沒有修改"; exit 0; fi
[ -z "$M" ] || login
confirm
recheck
STARTED=1
backup
if [ -n "$M" ]; then dhcp_apply DELETE "$M" "$RIP"; wait_dhcp remove "$M" "$RIP"; else verify_dhcpd remove "" "$IP"; fi
if has dns; then put_dns "$WORK/lab.hosts.new"; log "NAS DNS 已拿掉"; fi
if has ssh; then write_local "$WORK/ssh.new" "${C[SSH_CONF]}" "$WORK/ssh.orig"; log "ssh 設定已拿掉"; fi
if has list; then write_local "$WORK/hl.new" "${C[HOSTS_LIST]}" "$WORK/hl.orig"; log "主機清單已拿掉"; fi
wait_dns absent "$IP"
wait_hosts absent "$IP"
check_ssh absent
check_list absent
report_fails "remove $NAME 已寫入，但驗證沒過(備份在 $BK)"
notify "remove $NAME ${M:-} ${IP:-} 完成(${NEED[*]})"
log "完成:已拿掉 $NAME"
