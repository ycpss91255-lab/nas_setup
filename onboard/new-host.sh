#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
新主機上線:一個指令從「接上實驗室網路、用 DHCP 拿到 IP」做到「上線完成、驗證 0 個 NG」。
在管理用電腦(接在實驗室網段)上執行,依序:

  1. add-host   NAS 的 DHCP 保留、DNS、這台電腦的 ssh 設定(交給 NAS 的 DHCP 小幫手,不用登入 NAS)
  2. nfs        把所有主機的保留 IP 一次加進 NAS 的 NFS 允許名單，需要更新時才登入 NAS
                (「NAS 帳號 [預設]: 」直接 Enter 用預設帳號,密碼不顯示);
                名單裡已經有就不登入
  3. onboard    從 reboot 起用 SESSION_USER（未設定時用 ADMIN_USER）連線，步驟如下
                hostname admin tailscale timesync apthold uid ldapca ldap desktop homes sessionkey language
                folders engine rootless docker dockergc syslog hostaudit servermode noise sshdlog mdns monitor reboot gpu-exporter cleanup verify。
                主機還不在保留的 IP 時,從 NAS 租約找到它現在的 IP(核對 MAC)連進去,
                在 folders 之前讓它重新取得 IP、換到保留的 IP。步驟在主機的 systemd 暫時服務裡跑,
                SSH 連線因為換 IP 或安裝帳號被登出而中斷時,會用同一個管理帳號的 key 重新連線接著看進度
  4. zabbix     把 monitor 裝好的主機加進 Zabbix，呼叫 monitor/zabbix/add-node.sh add，
                NAS 管理員帳密和 nfs 那一步一樣

用法:
  bash onboard/new-host.sh --class CLASS [選項] <名稱> <MAC> [<名稱> <MAC> ...]

選項:
  --jobs N                 多台時同時執行的主機數上限，1 到 50，預設 10
  --class CLASS            機器類別(onboard.conf 的 CLASS_<類別>_*),一次執行的主機都用同一個類別
                           auto 依 NVIDIA 顯示卡選 AUTO_CLASS_NVIDIA 或 AUTO_CLASS_OTHER，限一台，
                           要給 --login，確認開始前會登入偵測，不能搭配 --dry-run
  --login USER             第一次登入用的帳號(安裝系統時建立的);已能用金鑰登入時不用給。
                           設定 SESSION_USER 時，從 sessionkey 或更早開始才用安裝帳號登入。
                           重新上線可給 ADMIN_USER 的值，先用 ssh-add 載入金鑰。此帳號會保留，密碼只給 sudo。
                           一般安裝帳號在上線最後(cleanup)確認管理帳號能用 key 登入、LDAP 帳號查得到,才刪掉這個帳號和家目錄;
                           不想刪就加 --skip cleanup
  --from STEP              從這一步接著做,前面的不再做。步驟:
                           add-host nfs hostname admin tailscale timesync apthold uid ldapca ldap desktop homes sessionkey language
                           folders engine rootless docker dockergc syslog hostaudit servermode noise sshdlog mdns monitor reboot gpu-exporter cleanup verify zabbix
  --current-ip 名稱=IP     主機現在的 IP(NAS 的租約找不到時才需要),可重複
  --hostkey-fp 名稱=指紋   主機金鑰指紋(主控台上 ssh-keygen -lf 看到的 SHA256:...),第一次連線前比對,不符就停;
                           可重複,只有一台時可以省略「名稱=」。沒給且 known_hosts 沒有這台時，開始前掃描並請你核對
  --skip LIST              跳過這些步驟,逗號分隔(可用的步驟同 --from),其他照做;例如不想刪安裝帳號時
                           用 --skip cleanup。onboard 的步驟交給 onboard.sh --skip
  --config FILE            onboard 設定檔,預設是 repo 上一層的 conf/onboard.conf
  --add-host-config FILE   add-host 設定檔,預設是環境變數 ADD_HOST_CONF,沒有的話是 repo 上一層的 conf/add-host.conf
  --bind-pw-file FILE      LDAP 查詢帳號的密碼檔(600,不能放在 repo 裡),沒給就開始前輸入
  --nas-pw-file FILE       NAS 管理員的密碼檔(600,不能放在 repo 裡),沒給就開始前輸入一次
  --nas-user USER          nfs 和 zabbix 用這個 NAS 帳號,不再問「NAS 帳號」
  --login-pw-file FILE     --login 帳號的密碼檔(600,不能放在 repo 裡):一般安裝帳號供 ssh 和 sudo 用，ADMIN_USER 只供 sudo 用,沒給就開始前輸入
  --admin-pw-file FILE     管理帳號的密碼檔(600,不能放在 repo 裡):admin 那一步設定密碼、之後用管理帳號登入時的 sudo 用,
                           設定 SESSION_USER 時只有執行 admin 才需要。此檔優先於 ADMIN_PW_NAS。
                           使用安裝帳號密碼檔做 admin 時，可由 NAS_SSH 在 NAS 上計算 ADMIN_PW_NAS 的雜湊。
  --session-pw-file FILE   個人管理帳號的 sudo 密碼檔(600,不能放在 repo 裡)，沒給就開始前輸入一次。
                           整個流程不用人在旁邊輸入時,依步驟給需要的密碼檔（含 --session-pw-file）、--nas-user、每台的 --hostkey-fp、--reboot 和 --yes
  --merge-to-ldap LIST     和 LDAP 帳號同名、要併入 LDAP 的本機帳號(這時 ldap 在 uid 前面)
  --reboot auto|manual     需要重開機時自動重開一次或手動處理，沒給時開始前詢問，沒有終端機時用 manual
  --reboot-wait SEC        等待重開機的秒數，預設 600
  --renew-wait SEC         主機重新取得 IP 後最多等幾秒換到保留的 IP,預設 180
  --dry-run                只檢查看得到的步驟(保留 IP、主機在不在保留 IP、NFS 名單),不改任何東西,
                           不登入 NAS 網頁,也不登入主機;--from verify 會在驗證後接著做 zabbix，可能修改 nodes.yml
  --yes                    開始前不再確認
  -h, --help               顯示這份說明

每一步都可以重複執行。中途停下時,照最後印出的指令加 --from 接著做。
結束碼:0 = 全部完成且驗證 0 個 NG;2 = 步驟都做完但驗證有 NG;
        3 = 主機還沒有 docker,停在第一個需要 docker 的步驟前。
            裝好 docker 後照提示加 --from rootless 或 --from monitor 接著做。
        4 = 等重開機，重開後加 --from reboot 接著做。同時有 3 和 4 時回 3。其他 = 失敗。
--dry-run 的結束碼:0 = 看得到的步驟都已完成;1 = 還有要做的步驟或檢查失敗。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }
warn() { echo "警告:$*" >&2; }

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
REPO="$(dirname "$(dirname "$SELF")")"
ROOT="${ONBOARD_ROOT:-$REPO}"
CONFDIR="$(dirname "$REPO")/conf"
CONFIG=""; AH_CONF="${ADD_HOST_CONF:-}"; CLASS=""; LOGIN=""; FROM=""; BIND=""; NAS_PW=""; NAS_USER=""; LOGIN_PW=""; ADMIN_PW=""; SESSION_PW=""; MERGE=""; SKIP_ARG=""; OB_SKIP=""
JOBS=10; DRY=0; YES=0; WAIT=180; REBOOT_MODE=""; REBOOT_WAIT=600
NAMES=(); MACS=(); KEEP=()
declare -A MAC=() CUR=() RIP=() A=() HFP=()
HFP_ONE=""

pos=()
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)         usage 0 ;;
        --jobs)            JOBS="${2:-}"
                           [[ $JOBS =~ ^([1-9]|[1-4][0-9]|50)$ ]] || die "--jobs 要給 1 到 50 的整數"
                           KEEP+=("$1" "$2"); shift 2 ;;
        --class)           CLASS="${2:?--class 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --login)           LOGIN="${2:?--login 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --from)            FROM="${2:?--from 要給值}"; shift 2 ;;
        --hostkey-fp)      v="${2:?--hostkey-fp 要給值}"
                           if [[ "$v" == *=* ]]; then HFP["${v%%=*}"]="${v#*=}"; else HFP_ONE="$v"; fi
                           KEEP+=("$1" "$2"); shift 2 ;;
        --skip)            SKIP_ARG="${SKIP_ARG:+${SKIP_ARG},}${2:?--skip 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --current-ip)      v="${2:?--current-ip 要給值}"; [[ "$v" =~ ^[^=]+=.+$ ]] || die "--current-ip 要寫成 名稱=IP:$v"
                           CUR["${v%%=*}"]="${v#*=}"; KEEP+=("$1" "$2"); shift 2 ;;
        --config)          CONFIG="${2:?--config 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --add-host-config) AH_CONF="${2:?--add-host-config 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --bind-pw-file)    BIND="${2:?--bind-pw-file 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --nas-pw-file)     NAS_PW="${2:?--nas-pw-file 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --nas-user)        NAS_USER="${2:?--nas-user 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --login-pw-file)   LOGIN_PW="${2:?--login-pw-file 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --session-pw-file) SESSION_PW="${2:?--session-pw-file 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --admin-pw-file)   ADMIN_PW="${2:?--admin-pw-file 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --merge-to-ldap)   MERGE="${2:?--merge-to-ldap 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --reboot)          REBOOT_MODE="${2:?--reboot 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --reboot-wait)     REBOOT_WAIT="${2:?--reboot-wait 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --renew-wait)      WAIT="${2:?--renew-wait 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --dry-run)         DRY=1; shift ;;
        --yes)             YES=1; shift ;;
        -*)                die "不認得的參數:$1(請看 --help)" ;;
        *)                 pos+=("$1"); shift ;;
    esac
done

[ -n "$CLASS" ] || die "要給 --class(請看 --help)"
[ ${#pos[@]} -gt 0 ] || die "要給 <名稱> <MAC>(請看 --help)"
[ $(( ${#pos[@]} % 2 )) -eq 0 ] || die "要給成對的 <名稱> <MAC>"
[[ -z "$REBOOT_MODE" || "$REBOOT_MODE" = auto || "$REBOOT_MODE" = manual ]] || die "--reboot 要給 auto 或 manual"
[[ "$REBOOT_WAIT" =~ ^[0-9]{1,6}$ ]] || die "--reboot-wait 要是秒數"
[[ "$WAIT" =~ ^[0-9]{1,4}$ ]] || die "--renew-wait 要是秒數"
for ((i=0; i<${#pos[@]}; i+=2)); do
    n="${pos[i]}"; m="$(tr 'A-F-' 'a-f:' <<< "${pos[i+1]}")"
    [[ "$n" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "名稱不合規則(小寫英數字與 -):$n"
    [[ "$m" =~ ^[0-9a-f]{2}(:[0-9a-f]{2}){5}$ ]] || die "MAC 格式不對(例如 02:00:00:00:00:01):${pos[i+1]}"
    for x in "${NAMES[@]}"; do [ "$x" != "$n" ] || die "名稱重複:$n"; done
    NAMES+=("$n"); MACS+=("$m"); MAC[$n]="$m"
done
if [ "$CLASS" = auto ]; then
    [ "$DRY" = 0 ] || die "--dry-run 不登入主機，請直接指定類別"
    [ "${#NAMES[@]}" = 1 ] || die "--class auto 一次只能偵測一台主機"
    [ -n "$LOGIN" ] || die "--class auto 要給 --login"
fi
if [ -n "$HFP_ONE" ]; then
    [ ${#NAMES[@]} -eq 1 ] || die "一次多台時 --hostkey-fp 要寫成 名稱=SHA256:..."
    HFP["${NAMES[0]}"]="$HFP_ONE"
fi
for n in "${!HFP[@]}"; do
    [[ " ${NAMES[*]} " == *" $n "* ]] || die "--hostkey-fp 的 $n 不在這次的主機裡"
    [[ "${HFP[$n]}" =~ ^SHA256:[A-Za-z0-9+/]{43}$ ]] || die "--hostkey-fp 的指紋要是 SHA256:<43 個字元>:${HFP[$n]}"
done
for n in "${!CUR[@]}"; do
    [[ " ${NAMES[*]} " == *" $n "* ]] || die "--current-ip 的 $n 不在這次的主機裡"
    [[ "${CUR[$n]}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "--current-ip 的 IP 不正確:${CUR[$n]}"
done
[ -z "$NAS_USER" ] || [[ "$NAS_USER" =~ ^[A-Za-z0-9._-]+$ ]] || die "--nas-user 不正確:$NAS_USER"
for f in "$BIND" "$NAS_PW" "$LOGIN_PW" "$ADMIN_PW" "$SESSION_PW"; do
    [ -n "$f" ] || continue
    [ -r "$f" ] || die "讀不到密碼檔:$f"
    for d in "$REPO" "$ROOT"; do
        case "$(readlink -f "$f")/" in "$(readlink -f "$d")"/*) die "密碼檔不能放在 repo 裡(會被打包送到目標機器):$f" ;; esac
    done
    case "$(stat -c %a "$f")" in 600|400) ;; *) die "密碼檔的權限要是 600(chmod 600 $f)" ;; esac
done

[ -n "$CONFIG" ] || CONFIG="$CONFDIR/onboard.conf"
[ -n "$AH_CONF" ] || AH_CONF="$CONFDIR/add-host.conf"
[ -r "$CONFIG" ] || die "讀不到 onboard 設定檔:$CONFIG(從 onboard/onboard.conf.example 複製一份來改)"
[ -r "$AH_CONF" ] || die "讀不到 add-host 設定檔:$AH_CONF(從 network/add-host.conf.example 複製一份來改)"
while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]] || continue
    v="${BASH_REMATCH[2]}"; while [[ "$v" == *" " ]]; do v="${v% }"; done
    A["${BASH_REMATCH[1]}"]="$v"
done < "$AH_CONF"
for k in NAS_SSH DHCP_IF HOSTS_PREFIX DNS_SERVER DOMAIN; do [ -n "${A[$k]:-}" ] || die "add-host 設定檔缺少 $k"; done
[[ "${A[NAS_SSH]}" =~ ^[A-Za-z0-9_][A-Za-z0-9._@-]*$ ]] || die "add-host 設定檔的 NAS_SSH 不正確"
[[ "${A[DHCP_IF]}" =~ ^[A-Za-z0-9._-]+$ ]] || die "add-host 設定檔的 DHCP_IF 不正確"
LEASES="${A[LEASES]:-/var/state/dhcp/dhcpd_${A[DHCP_IF]}.leases}"
[[ "$LEASES" =~ ^/[A-Za-z0-9._/-]+$ ]] || die "add-host 設定檔的 LEASES 不正確"

rssh() { ssh -o BatchMode=yes -o ConnectTimeout=10 "${A[NAS_SSH]}" "$@"; }
reserved_ip() {
    local ip
    ip="$(dig +short +time=2 +tries=2 "@${A[DNS_SERVER]}" "$1.${A[DOMAIN]}" A 2>/dev/null | sort -u || true)"
    [[ ! "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || echo "$ip"
}
at_ip() {
    local ip="$1" mac="$2" ok=0 seen st
    [ -n "$ip" ] && [ -n "$mac" ] || return 1
    ping -c1 -W1 "$ip" >/dev/null 2>&1 && ok=1
    read -r seen st < <(ip neigh show "$ip" 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="lladdr"){print tolower($(i+1)), $NF; exit}}') || true
    [ "${seen:-}" = "$mac" ] || return 1
    [ "$ok" = 1 ] || [ "${st:-}" = REACHABLE ]
}
lease_ip() {
    rssh "cat $LEASES" 2>/dev/null | awk -v m="$1" '
        $1=="lease"{ip=$2; st=""; hw=""}
        $1=="binding" && $2=="state"{st=$3; sub(/;$/,"",st)}
        $1=="hardware" && $2=="ethernet"{hw=tolower($3); sub(/;$/,"",hw)}
        $1=="}" && ip!=""{n++; S[ip]=st; H[ip]=hw; O[ip]=n; ip=""}
        END{best=""; bo=0; for(k in S) if(H[k]==m && S[k]=="active" && O[k]>bo){best=k; bo=O[k]} if(best!="") print best}' || true
}
key_alias() {
    local a
    a="$(ssh -G "$1" 2>/dev/null | awk '$1=="hostkeyalias"{print $2; exit}' || true)"
    printf '%s' "${a:-${A[HOSTS_PREFIX]}.$1}"
}

PW_DIR=""
trap '[ -z "$PW_DIR" ] || rm -rf -- "$PW_DIR"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

ask_password() {
    local file="$1" prompt="$2" confirm="${3:-0}" pw again dir d
    if [ -z "$PW_DIR" ]; then
        dir="${XDG_RUNTIME_DIR:-/tmp}"
        [ -d "$dir" ] && [ -w "$dir" ] || dir=/tmp
        PW_DIR="$(mktemp -d "$dir/new-host.XXXXXX")" || die "無法建立密碼暫存目錄"
        chmod 700 "$PW_DIR"
        for d in "$REPO" "$ROOT"; do
            case "$(readlink -f "$PW_DIR")/" in "$(readlink -f "$d")"/*) die "密碼暫存目錄不能放在 repo 裡，請調整 XDG_RUNTIME_DIR" ;; esac
        done
    fi
    while true; do
        printf '%s的密碼: ' "$prompt" >&4
        IFS= read -rs pw <&4 || die "沒有讀到密碼"
        echo >&4
        [ -n "$pw" ] || continue
        [ "$confirm" = 1 ] || break
        printf '再輸入一次密碼: ' >&4
        IFS= read -rs again <&4 || die "沒有讀到密碼"
        echo >&4
        [ "$pw" != "$again" ] || break
        echo "兩次密碼不同，請重新輸入" >&4
    done
    ( umask 077; printf '%s\n' "$pw" > "$PW_DIR/$file.pw" )
}

ask_key() {
    local i="$1" n="${NAMES[$1]}" ip fp ans
    ip="${CUR[$n]:-$(lease_ip "${MACS[i]}")}"
    [ -n "$ip" ] || ip="$(reserved_ip "$n")"
    [ -n "$ip" ] || die "找不到 $n 的 IP，請先讓主機開機並接上網路，還沒有修改任何東西"
    fp="$(ssh-keyscan -T 10 -t ed25519 "$ip" 2>/dev/null | ssh-keygen -lf - 2>/dev/null | awk 'NR==1{print $2}')" \
        || die "掃不到 $n ($ip) 的主機金鑰，請先讓主機開機並接上網路，還沒有修改任何東西"
    [[ "$fp" =~ ^SHA256:[A-Za-z0-9+/]{43}$ ]] || die "讀不到 $n 的指紋，請先讓主機開機並接上網路，還沒有修改任何東西"
    printf '%s (%s) 主機金鑰指紋 %s\n和主控台上的一樣嗎?[y/N] ' "$n" "$ip" "$fp" >&4
    read -r ans <&4 && [[ "$ans" =~ ^[Yy]$ ]] || die "已取消，沒有修改"
    HFP[$n]="$fp"
}

field() { awk -v k="$1" '$1==k{$1=""; sub(/^ /,""); print; exit}' <<< "$INFO"; }

match_key() {
    local n="$1" ip="$2" kh known="" scan h key fp
    matched=""
    kh="$(ssh -G "$n" 2>/dev/null | awk '$1=="userknownhostsfile"{print $2; exit}' || true)"
    [[ "$kh" != \~/* ]] || kh="$HOME/${kh#\~/}"
    if [ -f "$kh" ]; then
        known="$(ssh-keygen -F "$(key_alias "$n")" -f "$kh" 2>/dev/null | grep -v '^#' || true)"
    fi
    if [ -z "${HFP[$n]:-}" ] && [ -z "$known" ]; then
        [ "$CLASS" = auto ] || die "$n 沒有可比對的主機金鑰"
        { exec 4<>/dev/tty; } 2>/dev/null || die "--class auto 需要 --hostkey-fp $n"
        ask_key 0
        exec 4>&-
    fi
    scan="$(ssh-keyscan -T 10 "$ip" 2>/dev/null)" || scan=""
    if [ -z "$scan" ]; then
        [ "$CLASS" != auto ] || die "掃不到 $n 的主機金鑰"
        warn "掃不到 $n 的主機金鑰"
        return 69
    fi
    while read -r h t key; do
        [ -n "$key" ] && [[ "$h" != \#* ]] || continue
        fp="$(ssh-keygen -lf - <<< "$t $key" 2>/dev/null | awk '{print $2}')" || continue
        [[ "$fp" =~ ^SHA256:[A-Za-z0-9+/]{43}$ ]] || continue
        [ -z "${HFP[$n]:-}" ] || [ "${HFP[$n]}" = "$fp" ] || continue
        if [ -n "$known" ]; then
            awk -v t="$t" -v k="$key" '$2==t && $3==k{ok=1} END{exit !ok}' <<< "$known" || continue
        fi
        matched="$key"
        HFP[$n]="$fp"
        break
    done <<< "$scan"
    [ -n "$matched" ] || die "$n 的主機金鑰指紋不符，沒有登入"
}

detect_class() {
    local n="${NAMES[0]}" mac="${MACS[0]}" ip result k t matched
    local -A classes=()
    for k in AUTO_CLASS_NVIDIA AUTO_CLASS_OTHER; do
        classes[$k]="$(awk -F= -v k="$k" '$1==k{v=$2} END{print v}' "$CONFIG")"
        [[ "${classes[$k]}" =~ ^[a-z0-9]+$ && "${classes[$k]}" != auto ]] || die "請設定 $k 為有效的類別"
        INFO="$(bash "$ROOT/onboard/onboard.sh" info --config "$CONFIG" --class "${classes[$k]}")" || die "$k 的類別無效"
    done
    [[ "$LOGIN" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "--login 帳號格式不對"
    if [ "$LOGIN" != "$(field admin)" ] && [ -z "$LOGIN_PW" ]; then
        { exec 4<>/dev/tty; } 2>/dev/null || die "--class auto 需要 --login-pw-file"
        ask_password login "登入帳號 $LOGIN"
        LOGIN_PW="$PW_DIR/login.pw"
        exec 4>&-
    fi
    ip="${CUR[$n]:-$(lease_ip "$mac")}"
    [ -n "$ip" ] || ip="$(reserved_ip "$n")"
    [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "找不到 $n 的 IP，請用 --current-ip 指定"
    at_ip "$ip" "$mac" || die "$ip 上看不到 $n 的 MAC $mac，沒有登入"
    match_key "$n" "$ip"
    result="$(probe_display "$ip" "$t" "$matched")" || die "無法登入 $n 或讀取 PCI 裝置"
    case "$result" in
        nvidia) CLASS="${classes[AUTO_CLASS_NVIDIA]}"; log "偵測到 NVIDIA 顯示卡，類別用 $CLASS" ;;
        other) CLASS="${classes[AUTO_CLASS_OTHER]}"; log "沒有偵測到 NVIDIA 顯示卡，類別用 $CLASS" ;;
        *) die "$n 的 PCI 偵測輸出格式不對" ;;
    esac
}

probe_ssh() (
    local dir user="$4" opts=() identity
    dir="$(mktemp -d)" || exit 1
    trap 'rm -rf -- "$dir"' EXIT
    printf '%s %s %s\n' "$1" "$2" "$3" > "$dir/known_hosts" || exit 1
    if [ "$user" = "$LOGIN" ] && [ "$LOGIN" != "$(field admin)" ]; then
        printf '%s\n' '#!/bin/sh' 'exec head -n1 "$ONBOARD_SSH_PW"' > "$dir/askpass" || exit 1
        chmod 700 "$dir/askpass" || exit 1
        export SSH_ASKPASS="$dir/askpass" SSH_ASKPASS_REQUIRE=force ONBOARD_SSH_PW="$LOGIN_PW"
        opts=(-o PreferredAuthentications=password -o PasswordAuthentication=yes)
    else
        opts=(-o BatchMode=yes -o PreferredAuthentications=publickey)
        identity="$(field identity)"
        if [ "$user" = "$LOGIN" ]; then opts+=(-o IdentitiesOnly=no)
        elif [ -n "$identity" ]; then opts+=(-o IdentitiesOnly=yes); fi
        [ -z "$identity" ] || opts+=(-i "$identity")
    fi
    LC_ALL=C ssh -F /dev/null -o NumberOfPasswordPrompts=1 "${opts[@]}" \
        -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$dir/known_hosts" -o GlobalKnownHostsFile=/dev/null \
        -o ConnectTimeout=10 -- "$user@$1" "$5"
)

probe_display() {
    probe_ssh "$@" "$LOGIN" '
            set -e
            [ -r /sys/bus/pci/devices ] && [ -x /sys/bus/pci/devices ] || exit 1
            for d in /sys/bus/pci/devices/*; do
                [ -d "$d" ] || continue
                read -r vendor < "$d/vendor"
                read -r class < "$d/class"
                case "${vendor#0x}${class#0x}" in *[!0-9a-fA-F]*) exit 1 ;; esac
                case "$vendor:$class" in
                    0x10de:0x03????) echo nvidia; exit 0 ;;
                    0x????:0x??????) ;;
                    *) exit 1 ;;
                esac
            done
            echo other' </dev/null
}

[ "$CLASS" != auto ] || detect_class

IFS=',' read -ra _sk <<< "$SKIP_ARG"
for s in "${_sk[@]}"; do
    case "$s" in ""|add-host|nfs|zabbix) ;; *) OB_SKIP="${OB_SKIP:+${OB_SKIP},}$s" ;; esac
done
info_args=(info --config "$CONFIG" --class "$CLASS")
[ -z "$OB_SKIP" ] || info_args+=(--skip "$OB_SKIP")
[ -z "$MERGE" ] || info_args+=(--merge-to-ldap "$MERGE")
INFO="$(bash "$ROOT/onboard/onboard.sh" "${info_args[@]}")" || die "onboard.sh 讀不了設定檔或類別(看上面的訊息)"
read -ra OB <<< "$(field steps)"
SHARES="$(field shares)"; ADMIN="$(field admin)"; SESSION_USER="$(field session)"; SKIPS=",$(field skip),"
[ -z "$SESSION_USER" ] || [ "$LOGIN" != "$SESSION_USER" ] || die "--login 和 SESSION_USER 同名，安裝帳號請另外取名"
ROOTLESS="$(field rootless)"
[ ${#OB[@]} -gt 0 ] && [ -n "$ADMIN" ] || die "onboard.sh info 的輸出不對"

ALL=(add-host nfs "${OB[@]}" zabbix)
idx() { local i; for i in "${!ALL[@]}"; do [ "${ALL[$i]}" != "$1" ] || { echo "$i"; return 0; }; done; echo -1; }
FI=0
if [ -n "$FROM" ]; then
    FI="$(idx "$FROM")"
    [ "$FI" -ge 0 ] || die "不認得的步驟:$FROM(可用:${ALL[*]})"
fi
for s in "${_sk[@]}"; do [ -z "$s" ] || [ "$(idx "$s")" -ge 0 ] || die "--skip 不認得的步驟:$s(可用:${ALL[*]})"; done
in_range() { [ "$FI" -le "$(idx "$1")" ] && [[ ",$SKIP_ARG," != *",$1,"* ]]; }
skipped() { [[ "$SKIPS" == *",$1,"* ]]; }

REMOVE=""
if [ "$LOGIN" = "$ADMIN" ]; then
    log "保留本機備援管理帳號 $LOGIN，cleanup 不會刪除它"
elif [ -n "$LOGIN" ] && in_range cleanup && ! skipped cleanup; then
    REMOVE="$LOGIN"
    CHECK_USER="$(field ldap-check)"
    [ -n "$CHECK_USER" ] || die "上線最後要刪安裝帳號 $LOGIN,onboard 設定檔要有 LDAP_CHECK_USER(用來確認 LDAP 查得到帳號);不刪就加 --skip cleanup"
    [ "${LOGIN,,}" != "${CHECK_USER,,}" ] || [[ ",${MERGE,,}," == *",${LOGIN,,},"* ]] \
        || die "安裝帳號 $LOGIN 和 LDAP 帳號同名,要加 --merge-to-ldap $LOGIN(併入 LDAP,家目錄保留)"
fi

if in_range add-host && [ "${A[DHCP_MODE]:-helper}" != helper ]; then
    die "add-host 設定檔的 DHCP_MODE 是 ${A[DHCP_MODE]},會多一次 NAS 登入;改成 DHCP_MODE=helper(NAS 的 DHCP 小幫手,見 network/nas-dhcp-helper.md)"
fi

resume() {
    local step="$1" i v a=() only=" ${*:2} "
    [ $# -gt 1 ] || only=" ${NAMES[*]} "
    for ((i=0; i<${#KEEP[@]}; i+=2)); do
        v="${KEEP[i+1]}"
        case "${KEEP[i]}" in
            --class) [ "$v" != auto ] || v="$CLASS" ;;
            --current-ip|--hostkey-fp) [ "$step" != zabbix ] || continue
                                       [[ "$v" != *=* || "$only" == *" ${v%%=*} "* ]] || continue ;;
        esac
        a+=("${KEEP[i]}" "$v")
    done
    for i in "${!NAMES[@]}"; do
        [[ "$only" != *" ${NAMES[i]} "* ]] || a+=("${NAMES[i]}" "${MACS[i]}")
    done
    echo "  bash onboard/new-host.sh $(printf '%q ' "${a[@]}")--from ${step}$([ "$YES" = 0 ] || echo ' --yes')" >&2
}
stop_at() {
    echo "錯誤:$2" >&2
    echo "修好後從 $1 接著做(前面的步驟不會再做):" >&2
    resume "$1"
    exit 1
}

EXPORTS=""
exported() {
    awk -v s="$1" -v ip="$2" '{p=$1; gsub(/"/,"",p); n=split(p,a,"/"); if(a[n]==s) for(i=2;i<=NF;i++){split($i,b,"("); if(b[1]==ip) f=1}} END{exit !f}' <<< "$EXPORTS"
}
nfs_missing() {
    local ip s miss=()
    IFS=',' read -ra _sh <<< "$SHARES"
    for ip in "$@"; do
        for s in "${_sh[@]}"; do
            if ! exported "$s" "$ip"; then miss+=("$ip"); break; fi
        done
    done
    printf '%s\n' "${miss[@]}"
}

ob() {
    local n="$1"; shift
    local a=(--config "$CONFIG" --host "$n" --class "$CLASS" --name "$n" --no-nfs-allow "$@" --reboot "$REBOOT_MODE" --reboot-wait "$REBOOT_WAIT")
    [ -z "$MERGE" ] || a+=(--merge-to-ldap "$MERGE")
    [ -z "$BIND" ] || a+=(--bind-pw-file "$BIND")
    [ -z "$LOGIN_PW" ] || a+=(--login-pw-file "$LOGIN_PW")
    [ -z "$ADMIN_PW" ] || a+=(--admin-pw-file "$ADMIN_PW")
    [ -z "$SESSION_PW" ] || a+=(--session-pw-file "$SESSION_PW")
    [ -z "$OB_SKIP" ] || a+=(--skip "$OB_SKIP")
    [ -z "$REMOVE" ] || a+=(--remove-account "$REMOVE")
    bash "$ROOT/onboard/onboard.sh" "${a[@]}"
}

dry_run() {
    local i n ip rc s todo=0 lack=()
    log "檢查(--dry-run,不改任何東西,不登入 NAS 網頁,不登入主機)"
    if in_range add-host; then
        log "add-host(--dry-run)"
        rc=0; bash "$ROOT/network/add-host.sh" add "${pos[@]}" --config "$AH_CONF" --dry-run || rc=$?
        [ "$rc" -eq 0 ] || { warn "add-host 檢查失敗(結束碼 $rc)"; todo=1; }
    fi
    if [ -n "$SHARES" ] && in_range nfs; then EXPORTS="$(rssh 'cat /etc/exports' 2>/dev/null)" || { warn "讀不到 NAS 的 /etc/exports"; todo=1; }; fi
    for i in "${!NAMES[@]}"; do
        n="${NAMES[i]}"; ip="$(reserved_ip "$n")"
        echo
        log "$n(${MACS[i]})"
        if [ -z "$ip" ]; then echo "  要做   add-host:還沒有保留 IP,之後的步驟都還沒做"; todo=1; continue; fi
        echo "  已完成 保留 IP:$ip"
        if at_ip "$ip" "${MACS[i]}"; then
            echo "  已完成 主機已經在 $ip"
        else
            echo "  要做   主機不在 $ip(現在的 IP:${CUR[$n]:-$(lease_ip "${MACS[i]}")}),onboard 時會換過去"; todo=1
        fi
        if [ -n "$SHARES" ] && in_range nfs; then
            lack=()
            IFS=',' read -ra _sh <<< "$SHARES"
            for s in "${_sh[@]}"; do exported "$s" "$ip" || lack+=("$s"); done
            if [ ${#lack[@]} -eq 0 ]; then echo "  已完成 nfs:$SHARES 都有 $ip"
            else echo "  要做   nfs:${lack[*]} 的 NFS 允許名單還沒有 $ip"; todo=1; fi
        fi
    done
    echo
    log "onboard 各步做好了沒,要登入主機跑只讀的 verify 才知道(sudo 會問一次密碼,NAS 的 syslog 會多一筆 onboard-verify):"
    log "--from verify 驗證後還會執行 zabbix，會登入 NAS，可能修改 nodes.yml（跳過 monitor 的類別除外）"
    q="$(printf '%q ' "${KEEP[@]}" "${pos[@]}")"
    echo "  bash onboard/new-host.sh ${q}--from verify"
    log "只讀檢查 Zabbix 可執行以下指令"
    printf '  bash monitor/zabbix/add-node.sh check'
    printf ' --host %q' "${NAMES[@]}"
    printf ' --groups %q --config %q\n' "$(field allow)" "$AH_CONF"
    if [ "$todo" = 0 ]; then log "看得到的步驟都已完成"; exit 0; fi
    log "還有要做的步驟(見上面「要做」),去掉 --dry-run 執行"
    exit 1
}

[ "$DRY" = 0 ] || dry_run

s1=""
for s in "${OB[@]}"; do
    if in_range "$s" && ! skipped "$s"; then s1="$s"; break; fi
done
use_login() {
    local last=admin
    [ -z "$SESSION_USER" ] || last=sessionkey
    [ -n "$LOGIN" ] && [ -n "$s1" ] && [ "$(idx "$s1")" -le "$(idx "$last")" ]
}

MULTI=0
[ "${#NAMES[@]}" -eq 1 ] || MULTI=1
DO_REBOOT=0
if in_range reboot && ! skipped reboot; then DO_REBOOT=1; fi
ADMIN_PW_NAS=""
if [ -z "$ADMIN_PW" ] && in_range admin && ! skipped admin && { [ -n "$LOGIN_PW" ] || use_login; }; then
    if [[ $MULTI == 0 || $DO_REBOOT == 0 || $SESSION_USER ]]; then ADMIN_PW_NAS="$(field admin-pw-nas)"; fi
fi

prepare_inputs() {
    local missing=() opt n i kh ans confirm=0
    local -A unknown=()
    if use_login; then
        confirm=1
        [ -n "$LOGIN_PW" ] || missing+=(--login-pw-file)
    fi
    if [ -n "$s1" ]; then
        if [ -z "$SESSION_USER" ] || { in_range admin && ! skipped admin; }; then
            [ -n "${ADMIN_PW:-$ADMIN_PW_NAS}" ] || missing+=(--admin-pw-file)
        fi
        [ -z "$SESSION_USER" ] || [ -n "$SESSION_PW" ] || missing+=(--session-pw-file)
    fi
    if in_range ldap && ! skipped ldap && [ -z "$BIND" ]; then missing+=(--bind-pw-file); fi
    if { in_range nfs && [ -n "$SHARES" ]; } || { in_range zabbix && ! skipped monitor; }; then
        [ -n "$NAS_USER" ] || missing+=(--nas-user)
        [ -n "$NAS_PW" ] || missing+=(--nas-pw-file)
    fi
    if [ -n "$s1" ]; then
        for i in "${!NAMES[@]}"; do
            n="${NAMES[i]}"
            [ -z "${HFP[$n]:-}" ] || continue
            kh="$(ssh -G "$n" 2>/dev/null | awk '$1=="userknownhostsfile"{print $2; exit}' || true)"
            [[ "$kh" != \~/* ]] || kh="$HOME/${kh#\~/}"
            if [ ! -f "$kh" ] || ! ssh-keygen -F "$(key_alias "$n")" -f "$kh" >/dev/null 2>&1; then
                missing+=("--hostkey-fp $n")
                unknown[$n]="$i"
            fi
        done
    fi
    if in_range reboot && ! skipped reboot && [ -z "$REBOOT_MODE" ]; then missing+=(--reboot); fi
    [ "$YES" = 1 ] || missing+=(--yes)
    [ "${#missing[@]}" -gt 0 ] || return 0
    if ! { exec 4<>/dev/tty; } 2>/dev/null; then
        [ "${missing[*]}" = --reboot ] || die "沒有終端機，請一次補齊參數:${missing[*]}"
        REBOOT_MODE=manual
        KEEP+=(--reboot "$REBOOT_MODE")
        return 0
    fi
    for opt in "${missing[@]}"; do
        case "$opt" in
            --login-pw-file) ask_password login "登入帳號 $LOGIN"; LOGIN_PW="$PW_DIR/login.pw" ;;
            --admin-pw-file) ask_password admin "管理帳號 $ADMIN" "$confirm"; ADMIN_PW="$PW_DIR/admin.pw" ;;
            --session-pw-file) ask_password session "個人管理帳號 $SESSION_USER "; SESSION_PW="$PW_DIR/session.pw" ;;
            --bind-pw-file) ask_password bind "LDAP 查詢帳號"; BIND="$PW_DIR/bind.pw" ;;
            --nas-user)
                while true; do
                    printf 'NAS 帳號%s: ' "${A[NAS_USER]:+ [${A[NAS_USER]}]}" >&4
                    read -r NAS_USER <&4 || die "沒有讀到 NAS 帳號"
                    NAS_USER="${NAS_USER:-${A[NAS_USER]:-}}"
                    [[ "$NAS_USER" =~ ^[A-Za-z0-9._-]+$ ]] && break
                    echo "請輸入有效的 NAS 帳號" >&4
                done
                KEEP+=(--nas-user "$NAS_USER") ;;
            --nas-pw-file) ask_password nas "NAS 帳號 $NAS_USER"; NAS_PW="$PW_DIR/nas.pw" ;;
            --hostkey-fp*) ask_key "${unknown[${opt#* }]}" ;;
            --reboot)
                printf '需要重開機時自動重開嗎?[y/N] ' >&4
                if read -r ans <&4 && [[ "$ans" =~ ^[Yy]$ ]]; then REBOOT_MODE=auto; else REBOOT_MODE=manual; fi
                KEEP+=(--reboot "$REBOOT_MODE") ;;
        esac
    done
    [ "$YES" = 0 ] || exec 4>&-
}

echo "新主機上線:類別 $CLASS,步驟從 ${ALL[$FI]} 開始"
for i in "${!NAMES[@]}"; do echo "  - ${NAMES[i]} ${MACS[i]}"; done
echo "會依序做:${ALL[*]:$FI}"
[ -z "$SKIP_ARG" ] || echo "跳過:$SKIP_ARG"
prepare_inputs
if [ -n "$ADMIN_PW_NAS" ]; then
    ssh -o BatchMode=yes "$(field nas-ssh)" "test -r $ADMIN_PW_NAS" </dev/null >/dev/null || die "NAS 讀不到 ADMIN_PW_NAS，沒有修改"
fi
REBOOT_MODE="${REBOOT_MODE:-manual}"
if in_range reboot && ! skipped reboot; then
    if [ "$REBOOT_MODE" = auto ]; then echo "需要重開機時會自動重開一次，過程中連線會中斷再接回"
    else echo "需要重開機時不會自動重開，會說明怎麼接著做"; fi
fi
if [ "$YES" = 0 ]; then
    printf '開始嗎?[y/N] ' >&4
    read -r ans <&4 || true
    exec 4>&-
    [[ "${ans:-}" =~ ^[Yy]$ ]] || die "已取消,沒有修改"
fi

source "$ROOT/multi-host/multi-host.sh"
: "${MH_NAME:=new-host}"
declare -A STATUS=() RETRY=()
active=("${NAMES[@]}")
interrupted=0

current_ip() {
    local n="$1" m="${MAC[$1]}" ip="$2" cur
    if at_ip "$ip" "$m"; then echo "$ip"; return; fi
    cur="${CUR[$n]:-$(lease_ip "$m")}"
    [ -n "$cur" ] || { echo "NAS 的租約找不到 $n($m)現在的 IP;主機開機、接上網路了嗎?知道 IP 的話加 --current-ip $n=<IP>"; return 69; }
    at_ip "$cur" "$m" || { echo "$cur 上看不到 $n 的 MAC $m(主機不在這個 IP,或租約是舊的);在主機主控台看 ip -4 addr,用 --current-ip $n=<IP> 指定"; return 69; }
    echo "$cur"
}

check_login() {
    local n="$1" ip t matched user pw cmd=true msg rc=0
    ip="$(current_ip "$n" "$(reserved_ip "$n")")" || { warn "$ip"; return 69; }
    match_key "$n" "$ip" || return $?
    if use_login; then
        user="$LOGIN"; pw="$LOGIN_PW"
    elif [ -n "$SESSION_USER" ]; then
        user="$SESSION_USER"; pw="$SESSION_PW"
    else
        user="$ADMIN"; pw="$ADMIN_PW"
        if [ "$LOGIN" = "$ADMIN" ] && [ -n "$LOGIN_PW" ]; then pw="$LOGIN_PW"; fi
    fi
    [ -z "$pw" ] || cmd="sudo -S -p '' -v"
    msg="$(probe_ssh "$ip" "$t" "$matched" "$user" "$cmd" 2>&1 < <(
        if [ -n "$pw" ]; then awk 'NR==1{print; exit}' < "$pw"; fi
    ))" || rc=$?
    case "$rc" in
        0) return 0 ;;
        255) if [[ $msg != *"Permission denied"* ]]; then warn "$n 連不上"; return 69; fi
             if ! use_login || [ "$LOGIN" = "$ADMIN" ]; then warn "$n 不接受 $user 的金鑰"; return 1; fi ;;
        1|77) ;;
        *) warn "$n 登入檢查失敗（結束碼 $rc）"; return 1 ;;
    esac
    warn "$n 登入或 sudo 密碼錯誤"
    return 77
}

record_failure() {
    local n="$1" step="$2" label
    case "${MH_STATE[$n]}" in
        auth) label=密碼錯誤 ;;
        unreachable) label=連不上 ;;
        skipped) label=未執行 ;;
        stopped) label=已中斷 ;;
        *) label="失敗（${3:-$step}）" ;;
    esac
    if [[ ${MH_STATE[$n]} != skipped && -n ${MH_LOG_DIR:-} ]]; then label+=" $MH_LOG_DIR/$n.log"; fi
    STATUS[$n]="$label"
    RETRY[$n]="$step"
}

preflight() {
    local n rc auth=0 pending=("${NAMES[@]}") retry=()
    active=(); pos=()
    while (( ${#pending[@]} )); do
        rc=0
        mh_run --first-alone --jobs "$JOBS" -- check_login "${pending[@]}" || rc=$?
        case "$rc" in 130|143|129) interrupted=$rc ;; esac
        retry=()
        for n in "${pending[@]}"; do
            case "${MH_STATE[$n]}" in
                ok) active+=("$n"); pos+=("$n" "${MAC[$n]}"); continue ;;
                auth) auth=1 ;;
                skipped) retry+=("$n"); continue ;;
            esac
            record_failure "$n" "${ALL[FI]}" 登入檢查
        done
        if (( auth || interrupted || ${#retry[@]} == ${#pending[@]} )); then
            for n in "${retry[@]}"; do record_failure "$n" "${ALL[FI]}"; done
            break
        fi
        pending=("${retry[@]}")
    done
    if (( auth || interrupted )); then
        if (( auth )); then warn "登入或 sudo 密碼錯誤，尚未修改設定。已停止派工，其餘未執行的主機沒有試，請修正後整批重跑"; fi
        for n in "${active[@]}"; do STATUS[$n]=未執行; RETRY[$n]="${ALL[FI]}"; done
        active=(); pos=()
    fi
}

single_write() { "$@" 2>&3; }
shared_write() {
    local rc=0
    if (( MULTI )); then
        mh_shared "$@" || rc=$?
    else
        mh_shared single_write "$@" 3>&2 2> >(grep -vx '正在寫共用設定，寫完才會停' >&2) || rc=$?
    fi
    case "$rc" in
        130|143|129) interrupted=$rc; warn "共用設定已寫完，收到中斷要求，請依下方指令接著做" ;;
        75) warn "有別的工作在寫共用設定，請稍後再試" ;;
    esac
    return "$rc"
}

if (( MULTI )) && [ -n "$s1" ]; then preflight; fi

stop_batch() {
    local n step="$1" label="失敗（$1）"
    if (( interrupted )); then
        label=已中斷
        if (( !MH_SHARED_RC )); then step="$2"; fi
    elif (( MULTI )); then
        echo "錯誤：$3" >&2
    else
        stop_at "$step" "$3"
    fi
    for n in "${active[@]}"; do STATUS[$n]="$label"; RETRY[$n]="$step"; done
    active=()
}

if (( ${#active[@]} )) && in_range add-host; then
    log "【add-host】DHCP 保留、DNS、ssh 設定"
    rc=0; shared_write bash "$ROOT/network/add-host.sh" add "${pos[@]}" --config "$AH_CONF" --yes || rc=$?
    [ "$rc" -eq 0 ] || stop_batch add-host nfs "add-host 失敗(結束碼 $rc),看上面的訊息"
fi

named=()
for n in "${active[@]}"; do
    if [ "$FROM" = zabbix ]; then RIP[$n]="-"; named+=("$n"); continue; fi
    RIP[$n]="$(reserved_ip "$n")"
    if [ -n "${RIP[$n]}" ]; then named+=("$n"); continue; fi
    msg="查不到 $n 的保留 IP(NAS DNS 要剛好有一個 IP);add-host 做完了嗎?"
    (( MULTI )) || stop_at add-host "$msg"
    echo "錯誤:$msg" >&2
    STATUS[$n]="查不到保留 IP"; RETRY[$n]="${ALL[FI]}"
done
active=("${named[@]}")

if (( ${#active[@]} )) && in_range nfs; then
    if [ -z "$SHARES" ]; then
        log "【nfs】類別 $CLASS 不掛 NAS 資料夾,不用改 NFS 允許名單"
    else
        ips=(); for n in "${active[@]}"; do ips+=("${RIP[$n]}"); done
        EXPORTS="$(rssh 'cat /etc/exports' 2>/dev/null)" || { warn "讀不到 NAS 的 /etc/exports,當作名單裡都還沒有"; EXPORTS=""; }
        mapfile -t miss < <(nfs_missing "${ips[@]}" | grep . || true)
        if [ ${#miss[@]} -eq 0 ]; then
            log "【nfs】NAS 的 NFS 允許名單已經有 ${ips[*]}($SHARES),不用登入 NAS"
        else
            log "【nfs】把 ${miss[*]} 加進 NAS 的 NFS 允許名單($SHARES),這一步只登入一次"
            a=(add --config "$AH_CONF" --share "$SHARES")
            for ip in "${miss[@]}"; do a+=(--ip "$ip"); done
            [ -z "$NAS_PW" ] || a+=(--password-file "$NAS_PW")
            [ -z "$NAS_USER" ] || a+=(--user "$NAS_USER" --no-user-prompt)
            a+=(--yes)
            rc=0; shared_write bash "$ROOT/ldap/nas-nfs-access.sh" "${a[@]}" || rc=$?
            if (( rc )); then
                stop_batch nfs "${s1:-zabbix}" "NAS 的 NFS 允許名單沒有改成功(結束碼 $rc),看上面的訊息"
            else
                EXPORTS="$(rssh 'cat /etc/exports' 2>/dev/null)" || EXPORTS=""
                [ -z "$(nfs_missing "${miss[@]}" | grep . || true)" ] || warn "NAS 的 /etc/exports 還沒看到新的 IP;folders 掛載失敗時用 bash ldap/nas-nfs-access.sh list --config $AH_CONF 檢查"
            fi
        fi
    fi
fi

NG=(); NODOCKER=(); REBOOT=(); DONE=()
DOCKER_STEP=""
if in_range rootless && ! skipped rootless && [ "${ROOTLESS:-yes}" = yes ]; then
    DOCKER_STEP=rootless
elif in_range monitor && ! skipped monitor; then
    DOCKER_STEP=monitor
fi
resume_reboot() {
    [ ${#REBOOT[@]} -gt 0 ] || return 0
    echo "${REBOOT[*]} 等重開機，重開後接著做:" >&2
    resume reboot "${REBOOT[@]}"
}
stop_onboard() {
    if [ -n "$LOGIN" ] && [[ ",${MERGE,,}," == *",${LOGIN,,},"* ]]; then
        echo "${NAMES[0]} 的 $LOGIN 如果已經併入 LDAP(uid 那一步做完了),下面指令的 --from $s1 要改成 onboard 說的那一步;沒改會用安裝時的密碼登入,登不進去" >&2
    fi
    stop_at "$s1" "$1"
}

host_first() {
    local n="$1" ip="${RIP[$1]}" cur kmsg a=(--one-session)
    [ "$s1" = "${OB[0]}" ] || a+=(--from "$s1")
    if use_login || { [ -z "$SESSION_USER" ] && [ "$LOGIN" = "$ADMIN" ]; } || { [ "$s1" = reboot ] && [ -n "$LOGIN" ]; }; then a+=(--login "$LOGIN"); fi
    [ -z "$DOCKER_STEP" ] || a+=(--stop-without-docker)
    [ -z "${HFP[$n]:-}" ] || a+=(--hostkey-fp "${HFP[$n]}")
    if ! cur="$(current_ip "$n" "$ip")"; then
        if (( MULTI )); then warn "$cur"; return 69; fi
        stop_onboard "$cur"
    fi
    if [ "$cur" = "$ip" ]; then
        log "【onboard】$n 已經在保留的 IP $ip"
    else
        log "【onboard】$n 現在是 $cur,從這個 IP 連進去"
        a+=(--connect-ip "$cur" --host-key-alias "$(key_alias "$n")" --renew-to "$ip" --renew-mac "${MAC[$n]}" --renew-wait "$WAIT")
    fi
    if [ -n "${HFP[$n]:-}" ]; then kmsg="主機金鑰用 --hostkey-fp 比對"; else kmsg="主機金鑰已在 known_hosts"; fi
    log "【onboard】$n:從 $s1 開始($kmsg)"
    if (( MULTI && DO_REBOOT )); then a+=(--until monitor); fi
    ob "$n" "${a[@]}"
}

host_second() {
    local n="$1" a=(--one-session --from reboot)
    [ -z "$LOGIN" ] || a+=(--login "$LOGIN")
    [ -z "${HFP[$n]:-}" ] || a+=(--hostkey-fp "${HFP[$n]}")
    ob "$n" "${a[@]}"
}

classify() {
    case "$2" in
        0) DONE+=("$1") ;;
        2) NG+=("$1") ;;
        3) NODOCKER+=("$1") ;;
        4) REBOOT+=("$1") ;;
        *) stop_onboard "$1 的 onboard 沒有完成(結束碼 $2),看上面 onboard 的訊息;onboard 說的那一步也可以直接給 --from" ;;
    esac
}

run_hosts() {
    local start="$1" worker="$2" n step last rc=0 next=()
    local -A offset=()
    shift 2
    (( ${#active[@]} )) || return 0
    for n in "${active[@]}"; do
        offset[$n]="$(stat -c %s -- "$MH_LOG_DIR/$n.log" 2>/dev/null || echo 0)"
    done
    mh_run --jobs "$JOBS" "$@" --progress '【' -- "$worker" "${active[@]}" || rc=$?
    case "$rc" in 130|143|129) interrupted=$rc ;; esac
    for n in "${active[@]}"; do
        if [[ ${MH_STATE[$n]} == ok ]]; then
            if [[ $worker == host_first && $DO_REBOOT == 1 && ${MH_RC[$n]} == 0 ]]; then
                next+=("$n")
            else
                classify "$n" "${MH_RC[$n]}"
            fi
            continue
        fi
        if [[ $REBOOT_MODE == auto && $worker == host_second && ${MH_STATE[$n]} == fail && ${MH_RC[$n]} == 4 ]]; then
            classify "$n" 4
            continue
        fi
        step="$start"
        if [[ ${MH_STATE[$n]} != skipped ]]; then
            last="$(tail -c "+$((offset[$n]+1))" -- "$MH_LOG_DIR/$n.log" | sed -nE 's/.*【[0-9]+\/[0-9]+】[[:space:]]*([^:]+):.*/\1/p' | tail -1)" || last=""
            if [ "$(idx "$last")" -ge 0 ]; then step="$last"; fi
        fi
        record_failure "$n" "$step"
    done
    active=("${next[@]}")
}

if [ -z "$s1" ]; then
    DONE=("${active[@]}")
elif (( !MULTI && ${#active[@]} )); then
    n="${NAMES[0]}"
    rc=0; host_first "$n" || rc=$?
    classify "$n" "$rc"
elif (( ${#active[@]} )); then
    if [ "$(idx "$s1")" -gt "$(idx reboot)" ]; then
        run_hosts "$s1" host_first --first-alone --ok-codes 0,2,4
    elif (( !DO_REBOOT )); then
        run_hosts "$s1" host_first --ok-codes 0,2,3,4
    else
        if [ "$s1" != reboot ]; then run_hosts "$s1" host_first --ok-codes 0,3; fi
        if (( interrupted )); then
            for n in "${active[@]}"; do STATUS[$n]=未執行; RETRY[$n]=reboot; done
        else
            mode=(--first-alone --ok-codes "0,2,4")
            [ "$REBOOT_MODE" != auto ] || mode=(--disruptive --ok-codes "0,2")
            run_hosts reboot host_second "${mode[@]}"
        fi
    fi
fi

zabbix_failed=0
if [ "$FROM" = zabbix ] && skipped monitor; then
    log "這個類別不裝 monitor，略過 zabbix"
elif in_range zabbix && ! skipped monitor; then
    hosts=(); ready=()
    for i in "${!NAMES[@]}"; do
        n="${NAMES[i]}"
        [[ " ${DONE[*]} ${NG[*]} " == *" $n "* ]] || continue
        hosts+=(--host "$n"); ready+=("$n")
    done
    if (( interrupted )); then
        if (( ${#DONE[@]} )); then resume zabbix "${DONE[@]}"; fi
    elif [ ${#hosts[@]} -gt 0 ]; then
        log "【zabbix】加入主機並確認最新資料與下線告警"
        a=(add --config "$AH_CONF" "${hosts[@]}" --groups "$(field allow)")
        if [ "$(field gpu)" = yes ] && ! skipped gpu-exporter; then a+=(--gpu auto); fi
        [ -z "$NAS_PW" ] || a+=(--password-file "$NAS_PW")
        [ -z "$NAS_USER" ] || a+=(--user "$NAS_USER" --no-user-prompt)
        if ! shared_write bash "$ROOT/monitor/zabbix/add-node.sh" "${a[@]}"; then
            if (( interrupted )); then
                for n in "${ready[@]}"; do STATUS[$n]=已中斷; done
            else
                zabbix_failed=1
                echo "錯誤：加入 Zabbix 或檢查失敗，修好後從 zabbix 接著做" >&2
            fi
            resume zabbix "${ready[@]}"
        fi
    fi
fi

echo
for n in "${NAMES[@]}"; do
    st="完成"
    if [ "$zabbix_failed" -eq 1 ]; then st="Zabbix 步驟失敗"; fi
    [[ " ${NG[*]} " != *" $n "* ]] || st="驗證有 NG"
    [[ " ${NODOCKER[*]} " != *" $n "* ]] || st="等 docker"
    [[ " ${REBOOT[*]} " != *" $n "* ]] || st="等重開機"
    printf '  %-20s %-15s %s\n' "$n" "${RIP[$n]:--}" "${STATUS[$n]:-$st}"
done
if (( ${#RETRY[@]} )); then
    echo "修好後依步驟接著做" >&2
    for s in "${ALL[@]}"; do
        group=()
        for n in "${NAMES[@]}"; do
            if [[ ${RETRY[$n]:-} == "$s" ]]; then group+=("$n"); fi
        done
        if (( ${#group[@]} )); then resume "$s" "${group[@]}"; fi
    done
fi
if [ ${#NODOCKER[@]} -gt 0 ]; then
    echo "還要做:在 ${NODOCKER[*]} 裝好 docker(見 onboard/README.md#docker),再接著做:" >&2
    resume "$DOCKER_STEP" "${NODOCKER[@]}"
fi
if [ ${#NG[@]} -gt 0 ]; then
    echo "錯誤:${NG[*]} 的步驟都做完了,但驗證有 NG(看上面)。安裝系統時建立的帳號還沒刪時這是預期的:照 onboard/README.md#移除舊的本機帳號 處理後,再驗證:" >&2
    resume verify "${NG[@]}"
fi
resume_reboot
if (( interrupted )); then exit "$interrupted"; fi
if (( ${#RETRY[@]} )); then exit 1; fi
if [ ${#NODOCKER[@]} -gt 0 ]; then exit 3; fi
if [ ${#REBOOT[@]} -gt 0 ]; then exit 4; fi
if [ "$zabbix_failed" -eq 1 ]; then exit 1; fi
if [ ${#NG[@]} -gt 0 ]; then exit 2; fi
if [ "$FROM" = zabbix ]; then log "zabbix 步驟結束，未執行 verify"
elif skipped verify; then log "全部完成:${NAMES[*]} 上線(這個類別跳過 verify,沒有驗證)"
else log "全部完成:${NAMES[*]} 上線並驗證 0 個 NG"; fi
