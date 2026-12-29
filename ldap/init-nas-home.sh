#!/usr/bin/env bash
set -euo pipefail

CFG_NAS=""
CFG_BIND_USER="ldap-reader"
CFG_IMAGE="python:3.13-alpine"

SELF_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
MKHOME="$SELF_DIR/nas-mkhome.py"
NAS=""; USERS=(); BIND_USER=""; PW_FILE=""; IMAGE=""

usage() {
    cat <<'EOF'
用法:bash init-nas-home.sh --nas <NAS> --user <帳號>[,<帳號>...] [選項]

替 LDAP 帳號在 NAS 上建立家目錄(homes/<帳號>),不用該帳號的密碼,也不用等他登入 NAS。
在你自己的電腦上執行,透過 SSH 登入 NAS(要能執行 docker 的 NAS 管理員帳號):
  1. 用查詢帳號在 NAS 本機的 LDAP 查出每個帳號的 uid、gid
  2. 在 NAS 上跑一次性容器(--rm --network none,只掛 homes),以 root 建立家目錄:
     擁有者是該帳號、群組是它的主要群組、770,ACL 只有本人與 administrators 可進入
     (group:: 與 default:group:: 都是 ---)
已經有家目錄的帳號不動,可以重複執行。

選項
  --nas HOST            NAS 的 ssh 名稱或位址
  --user NAME           LDAP 帳號,可重複或用逗號 a,b,c
  --bind-user NAME      查詢用的 LDAP 帳號(預設 ldap-reader)
  --bind-pw-file FILE   查詢帳號密碼檔(600);沒給就執行時輸入
  --image IMAGE         容器映像(預設 python:3.13-alpine,NAS 上要已經有)
  -h, --help            顯示這份說明
EOF
}

die()  { echo "錯誤:$*" >&2; exit 2; }
log()  { echo "==> $*"; }
valid_name() { [[ "$1" =~ ^[A-Za-z0-9_-][A-Za-z0-9._-]*$ ]]; }

while [ $# -gt 0 ]; do
    case "$1" in
        --nas)          NAS="${2:?}"; shift 2 ;;
        --user)         IFS=',' read -ra _u <<< "${2:?}"; USERS+=("${_u[@]}"); shift 2 ;;
        --bind-user)    BIND_USER="${2:?}"; shift 2 ;;
        --bind-pw-file) PW_FILE="${2:?}"; shift 2 ;;
        --image)        IMAGE="${2:?}"; shift 2 ;;
        -h|--help)      usage; exit 0 ;;
        *)              die "不認得的參數:$1(請看 --help)" ;;
    esac
done

[ -f "$MKHOME" ] || die "找不到 $MKHOME"
[ -n "$NAS" ] || NAS="$CFG_NAS"
[ -n "$NAS" ] || die "要給 --nas"
[[ "$NAS" =~ ^[A-Za-z0-9._@-]+$ ]] || die "NAS 位址不正確:$NAS"
[ -n "$BIND_USER" ] || BIND_USER="$CFG_BIND_USER"
valid_name "$BIND_USER" || die "查詢帳號名稱不正確:$BIND_USER"
[ -n "$IMAGE" ] || IMAGE="$CFG_IMAGE"
[[ "$IMAGE" =~ ^[A-Za-z0-9._/:@-]+$ ]] || die "映像名稱不正確:$IMAGE"
[ ${#USERS[@]} -gt 0 ] || die "要給 --user"
clean=()
for u in "${USERS[@]}"; do
    u="$(echo "$u" | xargs)"
    [ -n "$u" ] || continue
    valid_name "$u" || die "帳號名稱不正確:$u"
    clean+=("$u")
done
[ ${#clean[@]} -gt 0 ] || die "沒有帳號"
USERS=("${clean[@]}")

if [ -n "$PW_FILE" ]; then
    [ -r "$PW_FILE" ] || die "讀不到 $PW_FILE"
    pw="$(head -n1 "$PW_FILE" | tr -d '\r\n')"
else
    [ -t 0 ] || die "需要互動式終端機,或用 --bind-pw-file"
    read -rsp "${BIND_USER} 的密碼:" pw; echo
fi
[ -n "$pw" ] || die "查詢帳號密碼是空的"

LOOKUP='set -eu
umask 077
f=$(mktemp)
trap "rm -f \"$f\"" EXIT
head -n1 | tr -d "\r\n" > "$f"
base=$(/sbin/getcfg "LDAP Server" base)
[ -n "$base" ] || exit 4
bu=$1; shift
for u in "$@"; do
    r=$(LDAPTLS_REQCERT=never ldapsearch -LLL -x -H ldaps://127.0.0.1 -D "uid=$bu,ou=people,$base" -y "$f" -b "ou=people,$base" "(uid=$u)" uidNumber gidNumber) || exit 3
    uid=$(printf "%s\n" "$r" | sed -n "s/^uidNumber: //p")
    gid=$(printf "%s\n" "$r" | sed -n "s/^gidNumber: //p")
    echo "$u ${uid:--} ${gid:--}"
done'

log "在 ${NAS} 查詢 ${#USERS[@]} 個帳號的 uid"
if ! found="$(printf '%s\n' "$pw" | ssh "$NAS" "sh -c '$LOOKUP' lookup $BIND_USER ${USERS[*]}")"; then
    pw=""
    die "LDAP 查詢失敗(查詢帳號密碼錯誤、LDAP 伺服器沒有啟動,或 ssh 連不上)"
fi
pw=""

entries=(); bad=()
for u in "${USERS[@]}"; do
    read -r _n uid gid < <(awk -v u="$u" '$1==u {print; exit}' <<< "$found") || true
    if [[ "${uid:-}" =~ ^[0-9]+$ ]] && [[ "${gid:-}" =~ ^[0-9]+$ ]] && [ "$uid" != 0 ]; then
        entries+=(--entry "$u:$uid:$gid")
    else
        bad+=("$u:LDAP 找不到這個帳號")
    fi
    uid=""; gid=""
done

out=""; rc=0
if [ ${#entries[@]} -gt 0 ]; then
    CREATE='set -eu
D=$(command -v docker 2>/dev/null || true)
[ -n "$D" ] || for c in /share/*/.qpkg/container-station/bin/docker; do [ -x "$c" ] && D=$c && break; done
[ -n "$D" ] || { echo "找不到 docker" >&2; exit 5; }
H=$(readlink -f /share/homes)
[ -d "$H" ] || { echo "找不到 /share/homes" >&2; exit 5; }
img=$1; shift
exec "$D" run -i --rm --network none -v "$H:/h" "$img" python3 - --homes /h "$@"'
    log "在 ${NAS} 建立家目錄"
    out="$(ssh "$NAS" "sh -c '$CREATE' create $IMAGE ${entries[*]}" < "$MKHOME")" || rc=$?
    [ -z "$out" ] || printf '%s\n' "$out"
fi

echo; log "結果"
for u in "${USERS[@]}"; do
    if grep -qx "created $u" <<< "$out"; then echo "  建立    $u"
    elif grep -qx "exists $u" <<< "$out"; then echo "  已存在  $u"
    fi
done
for x in "${bad[@]}"; do echo "  失敗    $x"; done
[ "$rc" -eq 0 ] || echo "  失敗    建立家目錄的容器結束碼 $rc"
[ ${#bad[@]} -eq 0 ] && [ "$rc" -eq 0 ]
