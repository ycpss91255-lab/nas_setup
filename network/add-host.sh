#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
新增或移除一台實驗室主機的固定 IP 與名稱。只要給名稱和 MAC,其他都自動處理:
  1. 自動挑一個沒人用的保留 IP(對照 NAS 的 DHCP 保留、DNS、這台電腦的 hosts,再 ping / 看 ARP)
  2. NAS 內建 DHCP 伺服器加一筆保留(用 NAS 網頁的 API,和網頁上「保留的 IP」是同一個設定)
  3. NAS DNS(CoreDNS 的 lab.hosts)加 <名稱>.<網域>
  4. 這台電腦的 hosts 與 ssh 設定照現有格式加上
做完會逐項驗證:名稱查得到、dhcpd 設定檢查通過、ssh -G 讀得懂。

用法:
  bash add-host.sh add    <名稱> <MAC> [選項]
  bash add-host.sh remove <名稱> [選項]

選項:
  --ip IP               不要自動挑，用這個 IP(仍會檢查有沒有人用)
  --dry-run             只列出會做什麼，不改任何東西，也不用密碼
  --yes                 不再確認
  --config FILE         站點設定檔，預設是環境變數 ADD_HOST_CONF,
                        沒有的話是 repo 上一層的 conf/add-host.conf
  --password-file FILE  NAS 管理員密碼檔(權限 600);沒給就當場輸入
  --otp CODE            兩步驟驗證碼;沒給而需要時在終端機問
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
WORK=""; SID=""; BASE=""; NAS_USER=""; STARTED=0
declare -A C=()

cleanup() {
    if [ -n "$SID" ]; then curl -sk --max-time 10 --data "logout=1&del_client=1&user=${NAS_USER}&sid=${SID}" "${BASE}/cgi-bin/authLogout.cgi" >/dev/null 2>&1 || true; fi
    [ -z "$WORK" ] || rm -rf "$WORK"
}
trap cleanup EXIT

pos=()
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)       usage 0 ;;
        --ip)            IP_ARG="${2:?--ip 要給值}"; shift 2 ;;
        --dry-run)       DRY=1; shift ;;
        --yes)           YES=1; shift ;;
        --config)        CONFIG="${2:?--config 要給值}"; shift 2 ;;
        --password-file) PW_FILE="${2:?--password-file 要給值}"; shift 2 ;;
        --otp)           OTP="${2:?--otp 要給值}"; shift 2 ;;
        -*)              die "不認得的參數:$1(請看 --help)" ;;
        *)               pos+=("$1"); shift ;;
    esac
done
[ ${#pos[@]} -gt 0 ] || usage 1
ACTION="${pos[0]}"
case "$ACTION" in
    add)    [ ${#pos[@]} -eq 3 ] || die "add 要給 <名稱> <MAC>"; NAME="${pos[1]}"; MAC="${pos[2]}" ;;
    remove) [ ${#pos[@]} -eq 2 ] || die "remove 要給 <名稱>"; NAME="${pos[1]}" ;;
    *)      usage 1 ;;
esac

[[ "$NAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "名稱不合規則(小寫英數字與 -,不能用 - 開頭或結尾):$NAME"

valid_ip() {
    local IFS=. o a
    [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    read -ra a <<< "$1"
    for o in "${a[@]}"; do [ "$((10#$o))" -le 255 ] || return 1; done
}

if [ "$ACTION" = add ]; then
    MAC="$(tr 'A-F-' 'a-f:' <<< "$MAC")"
    [[ "$MAC" =~ ^[0-9a-f]{2}(:[0-9a-f]{2}){5}$ ]] || die "MAC 格式不對(例如 02:00:00:00:00:01):${pos[2]}"
    [ $((16#${MAC:0:2} & 1)) -eq 0 ] || die "MAC 是群播位址，不能當主機的 MAC:$MAC"
    [ "$MAC" != 00:00:00:00:00:00 ] || die "MAC 不能全是 0"
fi
[ -z "$IP_ARG" ] || valid_ip "$IP_ARG" || die "--ip 不正確:$IP_ARG"
[ -z "$OTP" ] || [[ "$OTP" =~ ^[0-9]{4,10}$ ]] || die "--otp 只能是數字"

[ -n "$CONFIG" ] || CONFIG="$(cd "$HERE/../.." && pwd)/conf/add-host.conf"
[ -r "$CONFIG" ] || die "讀不到設定檔:$CONFIG(從 network/add-host.conf.example 複製一份來改)"
n=0
while IFS= read -r line || [ -n "$line" ]; do
    n=$((n+1))
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=([A-Za-z0-9._@:/,~\ *?=+%-]*)$ ]] || die "設定檔第 ${n} 行格式不對(只能是 KEY=值，值不能有引號、\$、;):$line"
    v="${BASH_REMATCH[2]}"
    [[ "$v" == \~/* ]] && v="$HOME/${v#\~/}"
    C["${BASH_REMATCH[1]}"]="$v"
done < "$CONFIG"
for k in NAS_SSH DHCP_IF DNS_HOSTS DNS_SERVER DOMAIN POOLS HOSTS_FILE HOSTS_PREFIX SSH_CONF SSH_PREFIX BACKUP_DIR; do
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
for k in DHCP_CONF DHCPD_CONF DHCPD_BIN NAS_ARP DNS_HOSTS; do
    [[ "${C[$k]}" =~ ^/[A-Za-z0-9._/@+-]+$ ]] || die "設定檔的 $k 要是絕對路徑，只能有英數字和 ._/@+-:${C[$k]}"
done
[[ "${C[NAS_SSH]}" =~ ^[A-Za-z0-9._@-]+$ ]] || die "設定檔的 NAS_SSH 不正確"
[[ "${C[DHCP_IF]}" =~ ^[A-Za-z0-9._-]+$ ]] || die "設定檔的 DHCP_IF 不正確"
valid_ip "${C[DNS_SERVER]}" || die "設定檔的 DNS_SERVER 要是 IP"
[[ "${C[WAIT_SECONDS]}" =~ ^[0-9]+$ ]] || die "設定檔的 WAIT_SECONDS 要是數字"
WAITS="${C[WAIT_SECONDS]}"
[ -z "$PW_FILE" ] && PW_FILE="${C[NAS_PW_FILE]}"
if [ -n "$PW_FILE" ]; then
    [ -r "$PW_FILE" ] || die "讀不到密碼檔:$PW_FILE"
    case "$(stat -c %a "$PW_FILE")" in 600|400) ;; *) die "密碼檔的權限要是 600(chmod 600 $PW_FILE)" ;; esac
fi
for f in "${C[HOSTS_FILE]}" "${C[SSH_CONF]}"; do [ -w "$f" ] || die "沒辦法寫入 $f"; done
command -v python3 >/dev/null || die "找不到 python3"

FQDN="${NAME}.${C[DOMAIN]}"
WNAME="${C[HOSTS_PREFIX]}.${NAME}"
WORK="$(mktemp -d)"; chmod 700 "$WORK"

rssh() { ssh -o BatchMode=yes -o ConnectTimeout=10 "${C[NAS_SSH]}" "$@"; }

fetch_nas() {
    rssh "cat ${C[DHCP_CONF]}" > "$WORK/nm.conf" 2>/dev/null || die "讀不到 NAS 的 ${C[DHCP_CONF]}(ssh ${C[NAS_SSH]})"
    rssh "cat ${C[DHCPD_CONF]}" > "$WORK/dhcpd.conf" 2>/dev/null || die "讀不到 NAS 的 ${C[DHCPD_CONF]}"
    rssh "cat ${C[DNS_HOSTS]}" > "$WORK/lab.hosts" 2>/dev/null || die "讀不到 NAS 的 ${C[DNS_HOSTS]}"
    rssh "cat ${C[NAS_ARP]}" > "$WORK/arp" 2>/dev/null || : > "$WORK/arp"
}

RES=(); USED_FIXED=(); RANGE_S=""; RANGE_E=""; MASK=""
parse_dhcp() {
    local out t a b c
    out="$("${PY[@]}" dhcp-parse "$WORK/nm.conf" "${C[DHCP_IF]}")" || die "NAS 的 DHCP 設定裡沒有介面 ${C[DHCP_IF]}"
    RES=(); USED_FIXED=()
    while IFS=$'\t' read -r t a b c; do
        case "$t" in
            range) RANGE_S="$a"; RANGE_E="$b" ;;
            mask)  MASK="$a" ;;
            used)  USED_FIXED+=("$a") ;;
            res)   RES+=("$a"$'\t'"$b"$'\t'"$c") ;;
        esac
    done <<< "$out"
    [ "$MASK" = 255.255.255.0 ] || die "目前只支援 /24 網段(NAS DHCP 的遮罩是 ${MASK:-空白})"
    valid_ip "$RANGE_S" && valid_ip "$RANGE_E" || die "讀不懂 NAS DHCP 的動態範圍"
    NET="${RANGE_S%.*}"
}

res_by() {
    local col="$1" val="$2" r
    for r in "${RES[@]}"; do
        IFS=$'\t' read -r -a f <<< "$r"
        [ "${f[$col]}" = "$val" ] && { printf '%s\n' "$r"; return 0; }
    done
    return 1
}

pairs() { "${PY[@]}" hosts-pairs "$1"; }
names_at() { awk -F'\t' -v ip="$1" '$1==ip{print $2}' "$2"; }
ips_of()   { awk -F'\t' -v n="$1" '$2==n{print $1}' "$2"; }

last_octet() { echo "$((10#${1##*.}))"; }
in_dynamic() { local o; o="$(last_octet "$1")"; [ "$o" -ge "$(last_octet "$RANGE_S")" ] && [ "$o" -le "$(last_octet "$RANGE_E")" ]; }
excluded() { [[ ",${C[EXCLUDE]// /}," == *",$(last_octet "$1"),"* ]]; }

owner_of() {
    local ip="$1" r n
    if r="$(res_by 2 "$ip")"; then IFS=$'\t' read -r n _ <<< "$r"; [ "$n" = "$NAME" ] || { echo "DHCP 保留 $n"; return 0; }; fi
    for n in $(names_at "$ip" "$WORK/dns.pairs"); do [ "$n" = "$FQDN" ] || { echo "DNS $n"; return 0; }; done
    for n in $(names_at "$ip" "$WORK/ws.pairs"); do [ "$n" = "$WNAME" ] || { echo "hosts $n"; return 0; }; done
    for n in "${USED_FIXED[@]}"; do [ "$n" = "$ip" ] && { echo "NAS DHCP 的閘道或 DNS"; return 0; }; done
    return 1
}

ROUTE_OK=0
alive() {
    local ip="$1" route
    if [ "$ROUTE_OK" = 0 ]; then
        route="$(ip -4 route get "$ip" 2>/dev/null | head -n1 || true)"
        [ -n "$route" ] && [[ "$route" != *" via "* ]] || die "這台電腦不在實驗室網段(到 $ip 要經過閘道),沒辦法確認 IP 有沒有人用;請接上實驗室網段再執行"
        ROUTE_OK=1
    fi
    ping -c1 -W1 "$ip" >/dev/null 2>&1 && return 0
    ip neigh show "$ip" 2>/dev/null | grep -q lladdr && return 0
    awk -v ip="$ip" '$1==ip && $3=="0x2"{f=1} END{exit f?0:1}' "$WORK/arp" && return 0
    return 1
}

pool_for() {
    local p g r list re
    read -ra list <<< "${C[POOLS]}"
    for p in "${list[@]}"; do
        g="${p%%=*}"; r="${p#*=}"
        [[ "$g" =~ ^[A-Za-z0-9._*?-]+$ && "$r" =~ ^([0-9]+)-([0-9]+)$ ]] || die "設定檔 POOLS 的格式不對(要是 名稱樣式=起-迄):$p"
        re="^$(sed 's/\./\\./g; s/\*/.*/g; s/?/./g' <<< "$g")\$"
        if [[ "$NAME" =~ $re ]]; then
            [[ "$r" =~ ^([0-9]+)-([0-9]+)$ ]]
            echo "${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"; return 0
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
    if ! timeout 5 bash -c 'printf "%s\n" "$2" > "/dev/tcp/$0/$1"' "${C[SYSLOG_HOST]}" "${C[SYSLOG_PORT]}" \
        "<$((8 + pri))>$ts $host add-host: $msg" 2>/dev/null; then
        warn "syslog 送不出去(${C[SYSLOG_HOST]}:${C[SYSLOG_PORT]})"
    fi
}

BK=""
backup() {
    mkdir -p "${C[BACKUP_DIR]}"; chmod 700 "${C[BACKUP_DIR]}"
    BK="${C[BACKUP_DIR]}/$(date +%Y%m%d-%H%M%S)-${ACTION}-${NAME}"
    mkdir -p "$BK"; chmod 700 "$BK"
    cp "$WORK/nm.conf" "$BK/nas-$(basename "${C[DHCP_CONF]}")"
    cp "$WORK/dhcpd.conf" "$BK/nas-$(basename "${C[DHCPD_CONF]}")"
    cp "$WORK/lab.hosts" "$BK/nas-$(basename "${C[DNS_HOSTS]}")"
    cp -p "${C[HOSTS_FILE]}" "$BK/$(basename "${C[HOSTS_FILE]}")"
    cp -p "${C[SSH_CONF]}" "$BK/$(basename "${C[SSH_CONF]}")"
    chmod 600 "$BK"/*
    log "備份:$BK"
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
    local pw="$1" code="${2:-}"
    ( umask 077
      printf 'user=%s&pwd=%s&remme=0&serviceKey=1' "$NAS_USER" "$(printf '%s' "$pw" | form_b64)" > "$WORK/body"
      [ -z "$code" ] || printf '&security_code=%s' "$code" >> "$WORK/body" )
    curl -sk --max-time 20 --data-binary @"$WORK/body" "${BASE}/cgi-bin/authLogin.cgi" || true
    rm -f "$WORK/body"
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
    [ -z "$SID" ] || return 0
    local pw resp code
    command -v curl >/dev/null || die "找不到 curl"
    BASE="${C[NAS_WEB]}"
    [ -n "$BASE" ] || BASE="$(ssh -G "${C[NAS_SSH]}" 2>/dev/null | awk '$1=="hostname"{print $2; exit}')"
    [[ "$BASE" =~ ^[A-Za-z0-9._:-]+$ ]] || die "NAS 網頁位址不正確:$BASE"
    BASE="https://$BASE"
    NAS_USER="${C[NAS_USER]}"
    [ -n "$NAS_USER" ] || NAS_USER="$(tty_read 'NAS 管理員帳號:' 0)" || die "設定檔沒有 NAS_USER,也沒有終端機可以問"
    [[ "$NAS_USER" =~ ^[A-Za-z0-9._-]+$ ]] || die "NAS 管理員帳號不正確:$NAS_USER"
    if [ -n "$PW_FILE" ]; then
        pw="$(head -n1 "$PW_FILE")"
    else
        pw="$(tty_read "NAS 管理員 ${NAS_USER} 的密碼:" 1)" || die "沒有密碼檔，也沒有終端機可以輸入密碼"
    fi
    [ -n "$pw" ] || die "密碼是空的"
    resp="$(auth_request "$pw")"
    [ -n "$resp" ] || die "連不到 ${BASE}"
    if [ "$(xml_field "$resp" authPassed)" != 1 ] && { [ "$(xml_field "$resp" need_2sv)" = 1 ] || [ "$(xml_field "$resp" need_2_step_verification)" = 1 ]; }; then
        code="$OTP"
        [ -n "$code" ] || code="$(tty_read '請輸入兩步驟驗證碼:' 1)" || die "需要兩步驟驗證碼，請加 --otp"
        [[ "$code" =~ ^[0-9]{4,10}$ ]] || die "兩步驟驗證碼只能是數字"
        resp="$(auth_request "$pw" "$code")"
    fi
    pw=""
    [ "$(xml_field "$resp" authPassed)" = 1 ] || die "登入 NAS 失敗(${NAS_USER})"
    SID="$(xml_field "$resp" authSid)"
    [[ "$SID" =~ ^[A-Za-z0-9]+$ ]] || die "NAS 沒有回傳 session"
    [ "$(xml_field "$resp" isAdmin)" = 1 ] || die "${NAS_USER} 不是 NAS 管理員"
}

dhcp_apply() {
    local act="$1" mac="$2" ip="$3" resp issue r i rc out
    login
    "${PY[@]}" combo-body "$act" "${C[DHCP_IF]}" "$NAME" "$mac" "$ip" > "$WORK/combo.json"
    resp="$(curl -sk --max-time 60 --data-binary @"$WORK/combo.json" "${BASE}/netmgr/api.fcgi/api/dhcpd/combo?sid=${SID}" || true)"
    if issue="$("${PY[@]}" issue-no <<< "$resp")"; then
        for ((i=0; i<30; i++)); do
            r="$(curl -sk --max-time 10 "${BASE}/netmgr/api.fcgi/api/asd?sid=${SID}&issue_no=${issue}" || true)"
            rc=0; out="$("${PY[@]}" asd-result <<< "$r")" || rc=$?
            case "$rc" in
                0) break ;;
                2) sleep 1 ;;
                *) die "NAS 回報 DHCP 設定失敗:$out" ;;
            esac
        done
    else
        warn "NAS 的回應看不懂($issue),改用讀回設定檔確認"
    fi
}

wait_dhcp() {
    local act="$1" mac="$2" ip="$3" i present out
    for ((i=0; i<=WAITS; i++)); do
        rssh "cat ${C[DHCP_CONF]}" > "$WORK/nm.after" 2>/dev/null || true
        present=0
        "${PY[@]}" dhcp-parse "$WORK/nm.after" "${C[DHCP_IF]}" 2>/dev/null | grep -qx "res"$'\t'"${NAME}"$'\t'"${mac}"$'\t'"${ip}" && present=1
        if { [ "$act" = add ] && [ "$present" = 1 ]; } || { [ "$act" = remove ] && [ "$present" = 0 ]; }; then break; fi
        [ "$i" -lt "$WAITS" ] && sleep 1
    done
    if ! out="$("${PY[@]}" dhcp-check "$WORK/nm.conf" "$WORK/nm.after" "${C[DHCP_IF]}" "$act" "$NAME" "$mac" "$ip")"; then
        die "NAS 的 DHCP 設定和預期不同(備份在 $BK):"$'\n'"$out"
    fi
    for ((i=0; i<=WAITS; i++)); do
        rssh "cat ${C[DHCPD_CONF]}" > "$WORK/dhcpd.after" 2>/dev/null || true
        if [ "$act" = add ]; then
            "${PY[@]}" dhcpd-has "$WORK/dhcpd.after" exact "$NAME" "$mac" "$ip" && break
        else
            "${PY[@]}" dhcpd-has "$WORK/dhcpd.after" any "$NAME" "$mac" "$ip" >/dev/null || break
        fi
        [ "$i" -lt "$WAITS" ] && sleep 1
    done
    if [ "$act" = add ]; then
        "${PY[@]}" dhcpd-has "$WORK/dhcpd.after" exact "$NAME" "$mac" "$ip" || die "${C[DHCPD_CONF]} 裡沒有 $NAME 的 host 區塊"
    else
        ! "${PY[@]}" dhcpd-has "$WORK/dhcpd.after" any "$NAME" "$mac" "$ip" >/dev/null || die "${C[DHCPD_CONF]} 裡還有 $NAME 的設定"
    fi
    rssh "${C[DHCPD_BIN]} -t -cf ${C[DHCPD_CONF]} >/dev/null 2>&1" || die "NAS 的 dhcpd 設定檢查沒過(${C[DHCPD_CONF]})"
    rssh "ps w" 2>/dev/null | grep -F -- "-cf ${C[DHCPD_CONF]}" | grep -q dhcpd || die "NAS 上 ${C[DHCP_IF]} 的 dhcpd 沒有在跑"
    local perms
    perms="$(rssh "stat -c '%a %n' ${C[DHCP_CONF]} ${C[DHCPD_CONF]}" 2>/dev/null || true)"
    while read -r p f; do
        [ -n "$p" ] || continue
        [ $((8#$p & 2)) -eq 0 ] || warn "NAS 的 $f 變成任何人都能寫($p),要用 root 改回 644"
    done <<< "$perms"
    log "DHCP 保留已確認:$NAME $mac $ip"
}

dhcpd_precheck() {
    "${PY[@]}" dhcpd-candidate "$WORK/dhcpd.conf" "$NAME" "$MAC" "$IP" > "$WORK/cand.conf" || die "沒辦法產生 dhcpd 的檢查用設定"
    rssh "t=\$(mktemp) && cat > \$t && ${C[DHCPD_BIN]} -t -cf \$t >/dev/null 2>&1; r=\$?; rm -f \$t; exit \$r" < "$WORK/cand.conf" \
        || die "加上 $NAME 之後 dhcpd 設定檢查沒過，沒有送出(NAS 上 ${C[DHCPD_BIN]} -t)"
    log "dhcpd 設定檢查通過(加上 $NAME 之後)"
}

put_dns() {
    local f="${C[DNS_HOSTS]}"
    rssh "m=\$(stat -c %a $f) && cat > $f.add-host.tmp && chmod \$m $f.add-host.tmp && mv $f.add-host.tmp $f" < "$1" || die "寫不進 NAS 的 $f"
}

wait_dns() {
    local want="$1" ip="$2" i a r
    for ((i=0; i<=WAITS; i++)); do
        a="$(dig +short +time=2 +tries=1 "@${C[DNS_SERVER]}" "$FQDN" A 2>/dev/null | head -n1 || true)"
        r="$(dig +short +time=2 +tries=1 "@${C[DNS_SERVER]}" -x "$ip" 2>/dev/null || true)"
        if [ "$want" = present ]; then
            [ "$a" = "$ip" ] && grep -qx "$FQDN." <<< "$r" && { log "DNS 已確認:$FQDN -> $ip,$ip -> $FQDN"; return 0; }
        else
            [ -z "$a" ] && ! grep -qx "$FQDN." <<< "$r" && { log "DNS 已確認查不到 $FQDN"; return 0; }
        fi
        [ "$i" -lt "$WAITS" ] && sleep 1
    done
    FAILS+=("DNS:${C[DNS_SERVER]} 查 $FQDN 得到「${a:-空}」,反查 $ip 得到「${r:-空}」")
}

wait_hosts() {
    local want="$1" ip="$2" i got
    for ((i=0; i<=WAITS; i++)); do
        got="$(getent hosts "$WNAME" 2>/dev/null | awk '{print $1; exit}' || true)"
        if [ "$want" = present ]; then [ "$got" = "$ip" ] && { log "這台電腦的 hosts 已確認:$WNAME -> $ip"; return 0; }
        else [ -z "$got" ] && { log "這台電腦的 hosts 已確認沒有 $WNAME"; return 0; }; fi
        [ "$i" -lt "$WAITS" ] && sleep 1
    done
    FAILS+=("hosts:getent hosts $WNAME 得到「${got:-空}」(同步 /etc/hosts 的服務沒有更新?)")
}

check_ssh() {
    local want="$1" g
    if [ "$want" = present ]; then
        g="$(ssh -G "$NAME" 2>&1)" || { FAILS+=("ssh:ssh -G $NAME 失敗:$g"); return 0; }
        grep -qx "hostkeyalias $WNAME" <<< "$g" || { FAILS+=("ssh:ssh -G $NAME 的 hostkeyalias 不是 $WNAME"); return 0; }
        ssh -G "${C[SSH_PREFIX]}.$NAME" >/dev/null 2>&1 || { FAILS+=("ssh:ssh -G ${C[SSH_PREFIX]}.$NAME 失敗"); return 0; }
        log "ssh 設定已確認:$NAME($(awk '$1=="user"{print "user "$2}' <<< "$g"),hostkeyalias $WNAME)"
    else
        g="$(ssh -G "$NAME" 2>&1)" || { FAILS+=("ssh:ssh -G 讀不懂設定檔:$g"); return 0; }
        ! grep -qx "hostkeyalias $WNAME" <<< "$g" || { FAILS+=("ssh:$NAME 還有 hostkeyalias $WNAME"); return 0; }
        log "ssh 設定已確認沒有 $NAME"
    fi
}

fetch_nas
parse_dhcp
pairs "$WORK/lab.hosts" > "$WORK/dns.pairs"
pairs "${C[HOSTS_FILE]}" > "$WORK/ws.pairs"
FAILS=()

if [ "$ACTION" = add ]; then
    IP=""; SRC=""
    if r="$(res_by 0 "$NAME")"; then
        IFS=$'\t' read -r _ m i <<< "$r"
        [ "$m" = "$MAC" ] || die "名稱 $NAME 在 DHCP 已經保留給 MAC $m($i),不是 $MAC;要換 MAC 請先 remove"
        IP="$i"; SRC="沿用 DHCP 既有的保留"
    fi
    if r="$(res_by 1 "$MAC")"; then
        IFS=$'\t' read -r nn _ i <<< "$r"
        [ "$nn" = "$NAME" ] || die "MAC $MAC 在 DHCP 已經保留給 $nn($i)"
    fi
    for src in dns ws; do
        f="$WORK/$src.pairs"; key="$FQDN"; [ "$src" = ws ] && key="$WNAME"
        for i in $(ips_of "$key" "$f"); do
            if [ -n "$IP" ] && [ "$i" != "$IP" ]; then die "$key 已經是 $i,和 $IP 不同;請先 remove 再加"; fi
            [ -n "$IP" ] || { IP="$i"; SRC="沿用 $key 既有的 IP"; }
        done
    done
    if [ -n "$IP_ARG" ]; then
        [ -z "$IP" ] || [ "$IP" = "$IP_ARG" ] || die "$NAME 已經是 $IP,和 --ip $IP_ARG 不同;要換 IP 請先 remove"
        if [ -z "$IP" ]; then
            IP="$IP_ARG"; SRC="--ip 指定"
            if excluded "$IP"; then warn "$IP 在設定檔的排除清單(EXCLUDE),因為是 --ip 指定，照樣使用"; fi
        fi
    fi
    if [ -z "$IP" ]; then
        IP="$(pick_ip)"; SRC="自動選出"
    else
        check_ip "$IP"
        if [ "$SRC" = "--ip 指定" ] && alive "$IP"; then die "$IP 有裝置在用(ping 或 ARP 有回應)"; fi
    fi
    check_ip "$IP"

    NEED=()
    res_by 0 "$NAME" >/dev/null || NEED+=(dhcp)
    "${PY[@]}" dns-insert "$WORK/lab.hosts" "$IP" "$FQDN" > "$WORK/lab.hosts.new"
    cmp -s "$WORK/lab.hosts" "$WORK/lab.hosts.new" || NEED+=(dns)
    "${PY[@]}" wsh-add "${C[HOSTS_FILE]}" "$IP" "$WNAME" > "$WORK/ws.new"
    cmp -s "${C[HOSTS_FILE]}" "$WORK/ws.new" || NEED+=(hosts)
    "${PY[@]}" ssh-add "${C[SSH_CONF]}" "${C[SSH_PREFIX]}" "${C[HOSTS_PREFIX]}" "$NAME" > "$WORK/ssh.new" || die "ssh 設定沒辦法自動加入(見上面的訊息)"
    cmp -s "${C[SSH_CONF]}" "$WORK/ssh.new" || NEED+=(ssh)

    echo "名稱:$NAME($FQDN)"
    echo "MAC:$MAC"
    echo "IP:$IP($SRC)"
    if [ ${#NEED[@]} -eq 0 ]; then
        log "$NAME 四個地方都已經設定好了，沒有變更"
        exit 0
    fi
    echo "要做的事:"
    for s in "${NEED[@]}"; do
        case "$s" in
            dhcp)  echo "  - NAS DHCP 保留($NAME $MAC -> $IP)" ;;
            dns)   echo "  - NAS DNS ${C[DNS_HOSTS]} 加一行:$IP $FQDN" ;;
            hosts) echo "  - 這台電腦的 ${C[HOSTS_FILE]} 加一行:$IP $WNAME" ;;
            ssh)   echo "  - 這台電腦的 ${C[SSH_CONF]}:Host ${C[SSH_PREFIX]}.$NAME、Host $NAME(HostKeyAlias $WNAME)" ;;
        esac
    done
    if [ "$DRY" = 1 ]; then log "--dry-run:沒有修改"; exit 0; fi
    if [[ " ${NEED[*]} " == *" dhcp "* ]]; then dhcpd_precheck; login; fi
    confirm
    lock
    STARTED=1
    backup
    if [[ " ${NEED[*]} " == *" dhcp "* ]]; then dhcp_apply POST "$MAC" "$IP"; wait_dhcp add "$MAC" "$IP"; fi
    if [[ " ${NEED[*]} " == *" dns "* ]]; then put_dns "$WORK/lab.hosts.new"; log "NAS DNS 已寫入"; fi
    if [[ " ${NEED[*]} " == *" hosts "* ]]; then cat "$WORK/ws.new" > "${C[HOSTS_FILE]}"; log "hosts 已寫入"; fi
    if [[ " ${NEED[*]} " == *" ssh "* ]]; then cat "$WORK/ssh.new" > "${C[SSH_CONF]}"; log "ssh 設定已寫入"; fi
    wait_dns present "$IP"
    wait_hosts present "$IP"
    check_ssh present
    if [ ${#FAILS[@]} -gt 0 ]; then
        printf '驗證沒過:\n' >&2; printf '  - %s\n' "${FAILS[@]}" >&2
        die "add $NAME $MAC $IP 已寫入，但驗證沒過(備份在 $BK)"
    fi
    notify "add $NAME $MAC $IP 完成(${NEED[*]})"
    log "完成:$NAME $MAC $IP。主機重新取得 IP(重開機或重新連線)後就會用這個位址"
    exit 0
fi

M=""; RIP=""
if r="$(res_by 0 "$NAME")"; then IFS=$'\t' read -r _ M RIP <<< "$r"; fi
"${PY[@]}" dns-remove "$WORK/lab.hosts" "$FQDN" > "$WORK/lab.hosts.new" || die "NAS DNS 沒辦法自動拿掉 $FQDN"
"${PY[@]}" wsh-remove "${C[HOSTS_FILE]}" "$WNAME" > "$WORK/ws.new" || die "hosts 沒辦法自動拿掉 $WNAME"
"${PY[@]}" ssh-remove "${C[SSH_CONF]}" "${C[SSH_PREFIX]}" "${C[HOSTS_PREFIX]}" "$NAME" > "$WORK/ssh.new" || die "ssh 設定沒辦法自動拿掉 $NAME"
IP="$RIP"
[ -n "$IP" ] || IP="$(ips_of "$FQDN" "$WORK/dns.pairs" | head -n1)"
[ -n "$IP" ] || IP="$(ips_of "$WNAME" "$WORK/ws.pairs" | head -n1)"
NEED=()
[ -n "$M" ] && NEED+=(dhcp)
cmp -s "$WORK/lab.hosts" "$WORK/lab.hosts.new" || NEED+=(dns)
cmp -s "${C[HOSTS_FILE]}" "$WORK/ws.new" || NEED+=(hosts)
cmp -s "${C[SSH_CONF]}" "$WORK/ssh.new" || NEED+=(ssh)
if [ ${#NEED[@]} -eq 0 ]; then log "沒有 $NAME 的設定，沒有變更"; exit 0; fi
echo "名稱:$NAME($FQDN)"
echo "IP:${IP:-無}  MAC:${M:-無}"
echo "要拿掉:"
for s in "${NEED[@]}"; do
    case "$s" in
        dhcp)  echo "  - NAS DHCP 保留($NAME $M $RIP)" ;;
        dns)   echo "  - NAS DNS ${C[DNS_HOSTS]} 的 $FQDN" ;;
        hosts) echo "  - 這台電腦的 ${C[HOSTS_FILE]} 的 $WNAME" ;;
        ssh)   echo "  - 這台電腦的 ${C[SSH_CONF]} 的 $NAME" ;;
    esac
done
if [ "$DRY" = 1 ]; then log "--dry-run:沒有修改"; exit 0; fi
[ -z "$M" ] || login
confirm
lock
STARTED=1
backup
if [ -n "$M" ]; then dhcp_apply DELETE "$M" "$RIP"; wait_dhcp remove "$M" "$RIP"; fi
if [[ " ${NEED[*]} " == *" dns "* ]]; then put_dns "$WORK/lab.hosts.new"; log "NAS DNS 已拿掉"; fi
if [[ " ${NEED[*]} " == *" hosts "* ]]; then cat "$WORK/ws.new" > "${C[HOSTS_FILE]}"; log "hosts 已拿掉"; fi
if [[ " ${NEED[*]} " == *" ssh "* ]]; then cat "$WORK/ssh.new" > "${C[SSH_CONF]}"; log "ssh 設定已拿掉"; fi
[ -z "$IP" ] || wait_dns absent "$IP"
[ -z "$IP" ] || wait_hosts absent "$IP"
check_ssh absent
if [ ${#FAILS[@]} -gt 0 ]; then
    printf '驗證沒過:\n' >&2; printf '  - %s\n' "${FAILS[@]}" >&2
    die "remove $NAME 已寫入，但驗證沒過(備份在 $BK)"
fi
notify "remove $NAME ${M:-} ${IP:-} 完成(${NEED[*]})"
log "完成:已拿掉 $NAME"
