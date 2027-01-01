#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
把一台主機的 IP 加進或移出 NAS(QTS)共用資料夾的 NFS 主機存取名單。
在管理用電腦上執行,經由 ssh(--ssh)連進 NAS,在 NAS 上用 NAS 管理員帳號呼叫網頁的 API,
和網頁上「NFS 主機存取」是同一個設定。一次可以給多個 IP,只登入一次。
登入、讀名單、寫名單都在同一條 ssh 連線裡;密碼經由這條連線的標準輸入送到 NAS,不出現在命令列,也不寫進檔案。

用法:
  bash nas-nfs-access.sh add    --nas NAS --ip IP [--ip IP ...] [選項]
  bash nas-nfs-access.sh remove --nas NAS --ip IP [--ip IP ...] [選項]
  bash nas-nfs-access.sh list   --nas NAS [選項]

  --nas NAS             NAS 位址,可用 ssh 設定名稱(只取 HostName);用在備份檔名與 DNS 反查
  --ip IP               主機的 IPv4 位址,可重複或用逗號 a,b
  --config FILE         站點設定檔,讀 NAS_SSH(沒給 --nas 時,也當 --ssh 的預設值)與 NAS_USER(預設帳號)
  --ssh HOST            連進 NAS 的 ssh 名稱(要能執行 docker 的管理員帳號),呼叫網頁 API 和改回根目錄 ACL 都用它,
                        預設是設定檔的 NAS_SSH,再來是 --nas
  --image IMAGE         改回根目錄 ACL 用的容器映像,預設 python:3.13-alpine(NAS 上要已經有)
  --share LIST          資料夾,逗號分隔,預設 homes,lab-share,public-share
  --user NAME           NAS 管理員帳號的預設值(優先於設定檔);有終端機時會問
                        「NAS 帳號 [預設]: 」,直接 Enter 就用預設值
  --password-file FILE  管理員密碼檔(權限 600);沒給就在終端機輸入(不顯示)
  --backup-dir DIR      改之前的設定存在這裡,預設 ~/.local/state/nas-nfs-access
  --dry-run             只列出會改什麼
  --yes                 不再確認
  --no-user-prompt      不問「NAS 帳號」,直接用 --user 或設定檔的 NAS_USER(無人值守時用)
  -h, --help            顯示這份說明

add:新的每一筆照名單第一筆的選項(rw、root_squash 等);已經在名單裡的 IP 不改。
remove:拿掉這些 IP,其他主機的選項不變;不在名單裡的不改;名單會變空時停止。
帳號、密碼都在終端機問:帳號顯示預設值,密碼不顯示。NAS 要求兩步驟驗證時停止。
結束時不登出,session 等 NAS 自然過期。
改之前每個資料夾的設定都存成 <時間>-<資料夾>.pre.xml(600),改完讀回來比對。
QTS 存 NFS 設定時會照網頁上的共用資料夾權限重寫資料夾本身(根目錄)的 ACL,
蓋掉在網頁上設不出來的權限(例如 homes 只給網域使用者穿越)。所以改之前先透過 ssh
用一次性容器(--rm --network none)讀下根目錄 ACL,存成 <時間>-<資料夾>.root-acl(600),
每個資料夾存檔後馬上寫回去並讀回比對;讀不到就全部都不改。
任何資料夾沒開 NFS、讀不到或欄位筆數不一致時,全部都不改。
套用時有一個資料夾沒改成功就停,印出已經改好的資料夾(那些不會自動改回)。
remove 的 IP 落在名單某個網段裡時停止,全部都不改。
TXT
    exit "${1:-1}"
}

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }

ACTION=""; NAS=""; IPS=(); CONFIG=""; SHARES="homes,lab-share,public-share"; USER_NAME=""; PW_FILE=""
SSH_HOST=""; IMAGE="python:3.13-alpine"; declare -A ROOTACL=()
BACKUP_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/nas-nfs-access"; DRY=0; YES=0; NO_USER_PROMPT=0; WORK=""; SID=""
API_IN=""; API_OUT=""; API_PID=""; API_RESP=""; API_TOK=""; SET_BODY=""
LISTS=(allowIp permission squash_option anonymous_uid anonymous_gid auth_sys krb5 krb5i krb5p)
DEFAULTS=(x rw root_squash 65534 65534 1 0 0 0)

api_close() {
    local n="${1:-5}" sig
    [ -z "$API_IN" ] || exec {API_IN}>&-
    [ -z "$API_OUT" ] || exec {API_OUT}<&-
    API_IN=""; API_OUT=""
    [ -n "$API_PID" ] || return 0
    for _ in $(seq $((n * 10))); do kill -0 "$API_PID" 2>/dev/null || break; sleep 0.1; done
    for sig in TERM KILL; do
        kill -0 "$API_PID" 2>/dev/null || break
        kill -s "$sig" "$API_PID" 2>/dev/null || true
        for _ in $(seq 20); do kill -0 "$API_PID" 2>/dev/null || break; sleep 0.1; done
    done
    wait "$API_PID" 2>/dev/null || true
    API_PID=""
}

LOCK=/tmp/nas-nfs-access.lock; LOCK_ID=""
lock() {
    local end=$((SECONDS + ${NFS_LOCK_WAIT:-600})) told=0 rc
    LOCK_ID="$$-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
    while :; do
        rc=0; ssh -T "$SSH_HOST" "ln -s $LOCK_ID $LOCK" </dev/null 2>"$WORK/lock.err" || rc=$?
        [ "$rc" -ne 0 ] || return 0
        [ "$rc" -ne 255 ] || die "ssh ${SSH_HOST} 連不上 NAS,全部都不改($(head -c 300 "$WORK/lock.err"))"
        [ "$SECONDS" -lt "$end" ] || die "拿不到 NAS 上的鎖 ${LOCK},可能有另一個 nas-nfs-access 正在改,全部都不改($(head -c 300 "$WORK/lock.err"))。確定沒有人在執行後,在 NAS 上執行 rm ${LOCK} 再重跑"
        [ "$told" = 1 ] || { log "另一個 nas-nfs-access 正在改,等它做完"; told=1; }
        sleep 1
    done
}

cleanup() {
    trap '' INT TERM HUP
    api_close
    if [ -n "$LOCK_ID" ] && ! ssh -T "$SSH_HOST" "[ \"\$(readlink $LOCK)\" != $LOCK_ID ] || rm $LOCK" </dev/null >/dev/null 2>&1; then
        echo "警告:沒辦法確認 NAS 上的鎖 ${LOCK} 已經刪掉,下次執行說拿不到鎖時,在 NAS 上執行 rm ${LOCK}" >&2
    fi
    [ -z "$WORK" ] || rm -rf "$WORK"
}
trap cleanup EXIT

case "${1:-}" in
    add|remove|list) ACTION="$1"; shift ;;
    -h|--help) usage 0 ;;
    *) usage 1 ;;
esac
while [ $# -gt 0 ]; do
    case "$1" in
        --nas)           NAS="${2:?}"; shift 2 ;;
        --ip)            IFS=',' read -ra _ips <<< "${2:?}"; IPS+=("${_ips[@]}"); shift 2 ;;
        --config)        CONFIG="${2:?}"; shift 2 ;;
        --ssh)           SSH_HOST="${2:?}"; shift 2 ;;
        --image)         IMAGE="${2:?}"; shift 2 ;;
        --share)         SHARES="${2:?}"; shift 2 ;;
        --user)          USER_NAME="${2:?}"; shift 2 ;;
        --password-file) PW_FILE="${2:?}"; shift 2 ;;
        --backup-dir)    BACKUP_DIR="${2:?}"; shift 2 ;;
        --dry-run)       DRY=1; shift ;;
        --yes)           YES=1; shift ;;
        --no-user-prompt) NO_USER_PROMPT=1; shift ;;
        -h|--help)       usage 0 ;;
        *)               die "不認得的參數:$1(請看 --help)" ;;
    esac
done

valid_ip() {
    local IFS=. o a
    [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    read -ra a <<< "$1"
    for o in "${a[@]}"; do [ "$((10#$o))" -le 255 ] || return 1; done
}

tty_read() {
    local prompt="$1" secret="$2" v
    { exec 3<>/dev/tty; } 2>/dev/null || return 1
    printf '%s' "$prompt" >&3
    if [ "$secret" = 1 ]; then read -rs v <&3 || true; printf '\n' >&3; else read -r v <&3 || true; fi
    exec 3>&-
    printf '%s' "$v"
}

conf_get() { sed -n "s/^$1=//p" "$CONFIG" | tail -n1 | tr -d '\r'; }

if [ -n "$CONFIG" ]; then
    [ -r "$CONFIG" ] || die "讀不到設定檔:$CONFIG"
    [ -n "$NAS" ] || NAS="$(conf_get NAS_SSH)"
    [ -n "$SSH_HOST" ] || SSH_HOST="$(conf_get NAS_SSH)"
    [ -n "$USER_NAME" ] || USER_NAME="$(conf_get NAS_USER)"
fi
[ -n "$NAS" ] || die "要給 --nas,或在 --config 的設定檔寫 NAS_SSH"
[[ "$NAS" =~ ^[A-Za-z0-9._-]+$ ]] || die "NAS 位址不正確:$NAS"
[ -n "$SSH_HOST" ] || SSH_HOST="$NAS"
[[ "$SSH_HOST" =~ ^[A-Za-z0-9._@-]+$ ]] || die "--ssh 不正確:$SSH_HOST"
[[ "$IMAGE" =~ ^[A-Za-z0-9._/:@-]+$ ]] || die "--image 不正確:$IMAGE"
[ -z "$USER_NAME" ] || [[ "$USER_NAME" =~ ^[A-Za-z0-9._-]+$ ]] || die "帳號不正確:$USER_NAME"
IP_LIST=()
if [ "$ACTION" != list ]; then
    declare -A _seen=()
    for ip in "${IPS[@]}"; do
        [ -n "$ip" ] || continue
        valid_ip "$ip" || die "IP 不正確:$ip"
        [ -z "${_seen[$ip]:-}" ] || continue
        _seen[$ip]=1; IP_LIST+=("$ip")
    done
    [ ${#IP_LIST[@]} -gt 0 ] || die "要給 --ip"
fi
IFS=',' read -ra SHARE_LIST <<< "$SHARES"
[ ${#SHARE_LIST[@]} -gt 0 ] || die "沒有資料夾"
for s in "${SHARE_LIST[@]}"; do [[ "$s" =~ ^[A-Za-z0-9._-]+$ ]] || die "資料夾名稱不正確:$s"; done
if [ -n "$PW_FILE" ]; then
    [ -r "$PW_FILE" ] || die "讀不到 --password-file:$PW_FILE"
    case "$(stat -c %a "$PW_FILE")" in 600|400) ;; *) die "--password-file 的權限要是 600(chmod 600 $PW_FILE)" ;; esac
fi
command -v ssh >/dev/null || die "找不到 ssh"
if [ "$NO_USER_PROMPT" = 0 ] && prompt_user="$(tty_read "NAS 帳號${USER_NAME:+ [${USER_NAME}]}: " 0)"; then
    [ -z "$prompt_user" ] || USER_NAME="$prompt_user"
fi
[ -n "$USER_NAME" ] || die "要給 --user(NAS 管理員帳號),或在 --config 的設定檔寫 NAS_USER"
[[ "$USER_NAME" =~ ^[A-Za-z0-9._-]+$ ]] || die "帳號不正確:$USER_NAME"
PW=""
if [ -n "$PW_FILE" ]; then
    PW="$(head -n1 "$PW_FILE")"
else
    PW="$(tty_read "NAS ${USER_NAME} 的密碼: " 1)" || die "沒有 --password-file,也沒有終端機可以輸入密碼"
fi
[ -n "$PW" ] || die "密碼是空的"

r="$(ssh -G "$NAS" 2>/dev/null | awk '$1=="hostname"{print $2; exit}' || true)"
[ -z "$r" ] || [ "$r" = "$NAS" ] || { log "NAS ${NAS} -> ${r}(來自 ssh 設定)"; NAS="$r"; }
WORK="$(mktemp -d)"; chmod 700 "$WORK"

xml_field() {
    local v
    v="$(sed -n "s/.*<$2>\(.*\)<\/$2>.*/\1/p" <<< "$1" | head -n1)"
    v="${v#<![CDATA[}"; printf '%s' "${v%]]>}"
}

form_b64() { base64 -w0 | sed 's/+/%2B/g; s#/#%2F#g; s/=/%3D/g'; }

uenc() {
    local LC_ALL=C s="$1" o="" c i
    for ((i = 0; i < ${#s}; i++)); do
        c="${s:i:1}"
        case "$c" in
            [A-Za-z0-9._~-]) o+="$c" ;;
            *) printf -v c '%%%02X' "'$c"; o+="$c" ;;
        esac
    done
    printf '%s' "$o"
}

API_REMOTE='set -u
IFS= read -r t || exit 1
echo nfsapi-ready
while IFS= read -r p && IFS= read -r d; do
    e=fail
    case "$p$d" in
        *\"*|*\\*) ;;
        *) if printf "url = \"https://127.0.0.1:443%s\"\ndata = \"%s\"\n" "$p" "$d" | curl -q -sk --noproxy "*" --max-time 30 -K - 2>/dev/null; then e=end; fi ;;
    esac
    d=""
    printf "\n%s-%s\n" "$t" "$e"
done'

api_start() {
    local line=""
    trap '' PIPE
    coproc NASAPI { exec ssh -T "$SSH_HOST" "sh -c '$API_REMOTE' nfsapi" 2>"$WORK/api.err"; }
    API_OUT="${NASAPI[0]}"; API_IN="${NASAPI[1]}"; API_PID="$NASAPI_PID"
    API_TOK="nfsapi-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
    printf '%s\n' "$API_TOK" 1>&"$API_IN" 2>/dev/null || true
    IFS= read -r -t 60 line <&"$API_OUT" || true
    [ "$line" = nfsapi-ready ] || die "ssh ${SSH_HOST} 連不上 NAS,沒有登入,全部都不改($(head -c 300 "$WORK/api.err" 2>/dev/null))"
}

api() {
    local line out="" re='^[A-Za-z0-9/._?&=%~,+-]*$'
    API_RESP=""
    [ -n "$API_IN" ] || return 1
    [[ "$1$2" =~ $re ]] && [ "${#2}" -lt 60000 ] || return 1
    if printf '%s\n%s\n' "$1" "$2" 1>&"$API_IN" 2>/dev/null; then
        while IFS= read -r -t 90 line <&"$API_OUT"; do
            if [ "$line" = "${API_TOK}-end" ]; then API_RESP="${out%$'\n'}"; return 0; fi
            [ "$line" != "${API_TOK}-fail" ] || break
            out+="$line"$'\n'
        done
    fi
    api_close 40
    return 1
}

login() {
    local resp
    api /cgi-bin/authLogin.cgi "user=${USER_NAME}&pwd=$(printf '%s' "$PW" | form_b64)&remme=0&serviceKey=1" || { PW=""; die "經由 ssh ${SSH_HOST} 呼叫 NAS 的登入 API 沒有回應($(head -c 300 "$WORK/api.err" 2>/dev/null))"; }
    PW=""
    resp="$API_RESP"
    [ -n "$resp" ] || die "NAS 上連不到 https://127.0.0.1:443"
    if [ "$(xml_field "$resp" need_2sv)" = 1 ] || [ "$(xml_field "$resp" need_2_step_verification)" = 1 ]; then
        die "NAS 要求兩步驟驗證(${USER_NAME}),腳本不支援,已停止,沒有改任何設定"
    fi
    [ "$(xml_field "$resp" authPassed)" = 1 ] || die "登入 NAS 失敗(${USER_NAME})"
    SID="$(xml_field "$resp" authSid)"
    [[ "$SID" =~ ^[A-Za-z0-9]+$ ]] || die "NAS 沒有回傳 session"
    [ "$(xml_field "$resp" isAdmin)" = 1 ] || die "${USER_NAME} 不是 NAS 管理員"
}

api_path() { printf '/cgi-bin/priv/privWizard.cgi?sid=%s&wiz_func=share_nfs_control' "$SID"; }

get_share() {
    api "$(api_path)&count=0.1" "action=get_share_nfs_control&sharename=$1"
}

declare -A V=()
declare -A RAW=()

count() { local a; IFS=',' read -ra a <<< "$1"; echo "${#a[@]}"; }

clean_list() { [ -z "$1" ] || [[ "$1" =~ ^[^,]+(,[^,]+)*$ ]]; }

parse_share() {
    local s="$1" x="$2" k n
    [ "$(xml_field "$x" Result)" = 0 ] && [[ "$x" == *"<shareNFS>"* ]] || die "讀不到 ${s} 的 NFS 設定"
    [ "$(xml_field "$x" shareName)" = "$s" ] || die "${s} 的回應是別的資料夾($(xml_field "$x" shareName)),全部都不改"
    [ "$(xml_field "$x" access)" = TRUE ] || die "${s} 沒有開 NFS 主機存取,全部都不改"
    for k in "${LISTS[@]}" sync wdelay secure; do
        [[ "$x" == *"<$k>"* ]] || die "${s} 的回應缺少 ${k},全部都不改"
        V["$s.$k"]="$(xml_field "$x" "$k")"
        clean_list "${V[$s.$k]}" || die "${s} 的 ${k} 有空的欄位,全部都不改"
    done
    n="$(count "${V[$s.allowIp]}")"
    [ -z "${V[$s.allowIp]}" ] && n=0
    for k in "${LISTS[@]}"; do
        if [ "$n" -eq 0 ]; then [ -z "${V[$s.$k]}" ] || die "${s} 的 ${k} 和 IP 筆數不同,全部都不改"; continue; fi
        [ "$(count "${V[$s.$k]}")" -eq "$n" ] || die "${s} 的 ${k} 筆數和 IP 筆數不同,全部都不改"
    done
    for k in sync wdelay secure; do [[ "${V[$s.$k]}" =~ ^[01]$ ]] || die "${s} 的 ${k} 不正確:${V[$s.$k]}"; done
}

has_ip() { [[ ",${V[$1.allowIp]}," == *",$2,"* ]]; }

ip_int() { local IFS=. a b c d; read -r a b c d <<< "$1"; echo $(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d )); }

covering_net() {
    local e a bits net mask
    IFS=',' read -ra a <<< "${V[$1.allowIp]}"
    for e in "${a[@]}"; do
        [[ "$e" =~ ^([0-9]{1,3}(\.[0-9]{1,3}){3})/([0-9]{1,2})$ ]] || continue
        net="${BASH_REMATCH[1]}"; bits="${BASH_REMATCH[3]}"
        [ "$bits" -le 32 ] || continue
        mask=$(( bits == 0 ? 0 : (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF ))
        if [ $(( $(ip_int "$2") & mask )) -eq $(( $(ip_int "$net") & mask )) ]; then printf '%s' "$e"; return 0; fi
    done
    return 1
}

new_lists() {
    local s="$1" k i j a ip out idx=() add=()
    declare -gA NEW=()
    IFS=',' read -ra a <<< "${V[$s.allowIp]}"
    for ip in "${IP_LIST[@]}"; do
        for i in "${!a[@]}"; do [ "${a[$i]}" != "$ip" ] || idx+=("$i"); done
        has_ip "$s" "$ip" || add+=("$ip")
    done
    for i in "${!LISTS[@]}"; do
        k="${LISTS[$i]}"
        IFS=',' read -ra a <<< "${V[$s.$k]}"
        if [ "$ACTION" = add ]; then
            for ip in "${add[@]}"; do
                if [ "$k" = allowIp ]; then a+=("$ip"); elif [ ${#a[@]} -gt 0 ]; then a+=("${a[0]}"); else a+=("${DEFAULTS[$i]}"); fi
            done
        else
            for j in "${idx[@]}"; do unset "a[$j]"; done
        fi
        out="$(IFS=,; echo "${a[*]}")"
        NEW["$k"]="$out"
    done
}

set_body() {
    local s="$1" b="" k v
    for k in sharename access allowIp permission squash_option anonymous_user anonymous_group auth_sys krb5 krb5i krb5p sync wdelay secure; do
        case "$k" in
            sharename) v="$s" ;;
            access) v=TRUE ;;
            anonymous_user) v="${NEW[anonymous_uid]}" ;;
            anonymous_group) v="${NEW[anonymous_gid]}" ;;
            sync|wdelay|secure) v="${V[$s.$k]}" ;;
            *) v="${NEW[$k]}" ;;
        esac
        b+="${b:+&}${k}=$(uenc "$v")"
    done
    SET_BODY="$b"
}

set_share() {
    set_body "$1"
    api "$(api_path)&action=set_share_nfs_control&count=0.3" "$SET_BODY"
}

ROOTACL_REMOTE='set -eu
mode=$1; img=$2; shift 2
D=$(command -v docker 2>/dev/null || true)
[ -n "$D" ] || for c in /share/*/.qpkg/container-station/bin/docker; do [ -x "$c" ] && D=$c && break; done
[ -n "$D" ] || { echo "找不到 docker" >&2; exit 5; }
v=""; i=0
for a in "$@"; do
    p=$(readlink -f "/share/${a%%=*}") && [ -d "$p" ] || { echo "找不到 /share/${a%%=*}" >&2; exit 6; }
    v="$v -v $p:/t$i"; i=$((i + 1))
done
exec "$D" run --rm -i --network none $v "$img" python3 - "$mode" "$@"'

ROOTACL_PY='import base64, os, sys
mode = sys.argv[1]
A, D = "system.posix_acl_access", "system.posix_acl_default"
def get(t, n):
    try:
        return base64.b64encode(os.getxattr(t, n)).decode()
    except OSError:
        return ""
for i, arg in enumerate(sys.argv[2:]):
    t = "/t%d" % i
    s, _, v = arg.partition("=")
    if mode == "set":
        acc, _, dft = v.partition(":")
        os.setxattr(t, A, base64.b64decode(acc))
        if dft:
            os.setxattr(t, D, base64.b64decode(dft))
        elif get(t, D):
            os.removexattr(t, D)
    print("%s=%s:%s" % (s, get(t, A), get(t, D)))'

rootacl() {
    local mode="$1" out line s
    shift
    printf '%s\n' "$ROOTACL_PY" > "$WORK/rootacl.py"
    out="$(ssh -T "$SSH_HOST" "sh -c '$ROOTACL_REMOTE' rootacl $mode $IMAGE $*" < "$WORK/rootacl.py" 2>"$WORK/rootacl.err")" || return 1
    declare -gA GOT=()
    while IFS= read -r line; do
        s="${line%%=*}"
        [[ "${line#*=}" =~ ^[A-Za-z0-9+/=]+:[A-Za-z0-9+/=]*$ ]] || return 1
        GOT[$s]="${line#*=}"
    done <<< "$out"
    for s in "$@"; do [ -n "${GOT[${s%%=*}]:-}" ] || return 1; done
}

[ "$ACTION" = list ] || [ "$DRY" -eq 1 ] || lock
api_start
login
for s in "${SHARE_LIST[@]}"; do
    get_share "$s" || true
    RAW[$s]="$API_RESP"
    parse_share "$s" "${RAW[$s]}"
done

host_label() {
    local name=""
    valid_ip "$1" || { printf '%s' "$1"; return 0; }
    if command -v dig >/dev/null 2>&1; then
        name="$(dig +short +time=2 +tries=1 -x "$1" "@${NAS}" 2>/dev/null | awk 'NF{print; exit}' || true)"
        name="${name%.}"
    fi
    [ -n "$name" ] || name="$(getent hosts "$1" 2>/dev/null | awk '{print $2; exit}' || true)"
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || name=""
    if [ -n "$name" ] && [ "$name" != "$1" ]; then printf '%s (%s)' "${name%%.*}" "$1"; else printf '%s' "$1"; fi
}

print_hosts() {
    local e a
    IFS=',' read -ra a <<< "$1"
    for e in "${a[@]}"; do printf '  %s\n' "$(host_label "$e")"; done
}

if [ "$ACTION" = list ]; then
    same=1
    for s in "${SHARE_LIST[@]}"; do [ "${V[$s.allowIp]}" = "${V[${SHARE_LIST[0]}.allowIp]}" ] || same=0; done
    first="${V[${SHARE_LIST[0]}.allowIp]}"
    n=0; [ -z "$first" ] || n="$(count "$first")"
    if [ "$same" -eq 1 ] && [ ${#SHARE_LIST[@]} -gt 1 ]; then
        k="${#SHARE_LIST[@]} 個"; [ ${#SHARE_LIST[@]} -ne 3 ] || k="三個"
        printf '%s資料夾的清單相同(%s),共 %s 台:\n' "$k" "$(IFS=、; echo "${SHARE_LIST[*]}")" "$n"
        print_hosts "$first"
    else
        for s in "${SHARE_LIST[@]}"; do
            n=0; [ -z "${V[$s.allowIp]}" ] || n="$(count "${V[$s.allowIp]}")"
            printf '%s(共 %s 台):\n' "$s" "$n"
            print_hosts "${V[$s.allowIp]}"
        done
    fi
    exit 0
fi

todo=(); covered=()
IP_TEXT="$(IFS=,; echo "${IP_LIST[*]}")"
for s in "${SHARE_LIST[@]}"; do
    change=0
    for ip in "${IP_LIST[@]}"; do
        if [ "$ACTION" = add ]; then
            if has_ip "$s" "$ip"; then log "${s}:已經有 ${ip},不改"; else change=1; fi
        else
            if net="$(covering_net "$s" "$ip")"; then covered+=("${s}:${ip}(${net})"); fi
            if has_ip "$s" "$ip"; then change=1; else log "${s}:沒有 ${ip} 這一筆,不改"; fi
        fi
    done
    [ "$change" -eq 1 ] || continue
    if [ "$ACTION" = remove ]; then
        new_lists "$s"
        [ -n "${NEW[allowIp]}" ] || die "${s} 拿掉 ${IP_TEXT} 後名單會變空,全部都不改"
    fi
    todo+=("$s")
done
[ ${#covered[@]} -eq 0 ] || die "這些 IP 還在資料夾名單的網段裡,拿掉單一筆也還能存取:${covered[*]}。要先在網頁上拆開網段,全部都不改"
[ ${#todo[@]} -gt 0 ] || { log "不用改"; exit 0; }

for s in "${todo[@]}"; do
    new_lists "$s"
    set_body "$s"
    [ "${#SET_BODY}" -lt 60000 ] || die "${s} 寫回的內容太長(${#SET_BODY} 字元),全部都不改"
    log "${s}:${V[$s.allowIp]} -> ${NEW[allowIp]}"
done
[ "$DRY" -eq 0 ] || { log "(dry-run)沒有改"; exit 0; }
if [ "$YES" -eq 0 ]; then
    [ -t 0 ] || die "沒有 --yes 時需要互動式終端機確認"
    read -rp "套用到 ${NAS}?[y/N] " a
    [ "${a,,}" = y ] || die "取消"
fi

( umask 077; mkdir -p "$BACKUP_DIR" )
ts="$(date +%Y%m%d-%H%M%S)-${NAS}-$$"
for s in "${todo[@]}"; do
    f="$BACKUP_DIR/${ts}-${s}.pre.xml"
    [ ! -e "$f" ] || die "備份檔已經存在:$f"
    ( umask 077; set -o noclobber; printf '%s\n' "${RAW[$s]}" > "$f" )
done
if ! rootacl get "${todo[@]}"; then
    die "讀不到資料夾根目錄的 ACL(ssh ${SSH_HOST} 要能執行 docker,映像 ${IMAGE} 要已經在 NAS 上;$(head -c 300 "$WORK/rootacl.err" 2>/dev/null)),全部都不改"
fi
for s in "${todo[@]}"; do
    ROOTACL[$s]="${GOT[$s]}"
    f="$BACKUP_DIR/${ts}-${s}.root-acl"
    ( umask 077; set -o noclobber; printf '%s=%s\n' "$s" "${ROOTACL[$s]}" > "$f" )
done
log "改之前的設定:${BACKUP_DIR}/${ts}-*.pre.xml、${ts}-*.root-acl"

done_list=()
for s in "${todo[@]}"; do
    new_lists "$s"
    want="${NEW[allowIp]}"
    set_share "$s" || true
    resp="$API_RESP"
    get_share "$s" || true
    x="$API_RESP"
    got="$(xml_field "$x" allowIp)"
    if ! rootacl set "${s}=${ROOTACL[$s]}" || [ "${GOT[$s]}" != "${ROOTACL[$s]}" ]; then
        die "${s} 的 NFS 設定已經存了,但根目錄 ACL 沒有改回存檔前的樣子(QTS 可能已經改寫);存檔前的值在 ${BACKUP_DIR}/${ts}-${s}.root-acl,照 README「根目錄 ACL」手動改回。後面的資料夾不改。已經改好的:${done_list[*]:-<無>}"
    fi
    if [ "$(xml_field "$resp" Result)" != 0 ] || [ "$(xml_field "$x" Result)" != 0 ] || [ "$(xml_field "$x" shareName)" != "$s" ] || [ "$got" != "$want" ]; then
        die "${s} 狀態不明(可能已經改了一部分;讀回 ${got:-<空白>},應該是 ${want}),後面的資料夾不改。已經改好的:${done_list[*]:-<無>};改之前的設定在 ${BACKUP_DIR}/${ts}-*.pre.xml"
    fi
    log "${s}:完成(根目錄 ACL 已改回)"; done_list+=("$s")
done
