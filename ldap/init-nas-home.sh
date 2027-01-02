#!/usr/bin/env bash
set -euo pipefail

CFG_NAS=""
CFG_IMAGE="python:3.13-alpine"

SELF_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
MKHOME="$SELF_DIR/nas-mkhome.py"
NAS=""; USERS=(); BIND_USER=""; PW_FILE=""; IMAGE=""; CONFIG=""; GIVEN=()

usage() {
    cat <<'EOF'
用法:bash init-nas-home.sh [remove] [--config <站點設定檔>] [--nas <NAS>] --user <帳號>[,<帳號>...] [選項]
      bash init-nas-home.sh [remove] [--config <站點設定檔>] [--nas <NAS>] --entry <帳號>:<uid>:<gid> [--entry ...]

替 LDAP 帳號在 NAS 上建立家目錄(homes/<帳號>),不用該帳號的密碼,也不用等他登入 NAS。
在你自己的電腦上執行,透過 SSH 登入 NAS(要能執行 docker 的 NAS 管理員帳號):
  1. 用查詢帳號在 NAS 本機的 LDAP 查出每個帳號的 uid、gid
  2. 在 NAS 上跑一次性容器(--rm --network none,只掛 homes),以 root 建立家目錄:
     擁有者是該帳號、群組是它的主要群組、770,ACL 只有本人與 administrators 可進入
     (group:: 與 default:group:: 都是 ---)
已經有家目錄的帳號不動,可以重複執行。

remove 使用相同選項，只刪除空的、設定仍和建立時相同的家目錄。不存在也算成功。
有資料的家目錄會保留，要刪除請用 NAS 網頁處理，誤刪請用 NAS 快照還原。

選項
  --config FILE         站點設定檔(格式同 onboard/onboard.conf.example),讀 NAS_SSH 與 SCAN_USER;
                        沒給時有 onboard/onboard.conf 就讀它
  --nas HOST            NAS 的 ssh 名稱(要能執行 docker 的帳號,優先於設定檔的 NAS_SSH)
  --user NAME           LDAP 帳號,可重複或用逗號 a,b,c
  --entry NAME:UID:GID  直接給 uid/gid,不查 LDAP、不問密碼(給其他腳本呼叫),可重複
  --bind-user NAME      查詢用的 LDAP 帳號，沒有預設值，由參數或站點設定檔的 SCAN_USER 指定
  --bind-pw-file FILE   查詢帳號密碼檔(600);沒給就執行時輸入
  --image IMAGE         容器映像(預設 python:3.13-alpine,NAS 上要已經有)
  -h, --help            顯示這份說明
EOF
}

die()  { echo "錯誤:$*" >&2; exit 2; }
log()  { echo "==> $*"; }
valid_name() { [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]]; }
valid_id() { [[ "$1" =~ ^(0|[1-9][0-9]{0,9})$ ]] && [ "$1" -lt 4294967295 ]; }
trim() { local v="$1"; v="${v#"${v%%[![:space:]]*}"}"; printf '%s' "${v%"${v##*[![:space:]]}"}"; }

need() { [ $# -ge 2 ] && [ -n "$2" ] || die "$1 要給值"; }
action=建立
if [ "${1:-}" = remove ]; then
    action=刪除
    shift
fi
while [ $# -gt 0 ]; do
    case "$1" in
        --config|--nas|--entry|--user|--bind-user|--bind-pw-file|--image) need "$@" ;;
    esac
    case "$1" in
        --config)       CONFIG="$2"; shift 2 ;;
        --nas)          NAS="$2"; shift 2 ;;
        --entry)        GIVEN+=("$2"); shift 2 ;;
        --user)         IFS=',' read -ra _u <<< "$2"; USERS+=("${_u[@]}"); shift 2 ;;
        --bind-user)    BIND_USER="$2"; shift 2 ;;
        --bind-pw-file) PW_FILE="$2"; shift 2 ;;
        --image)        IMAGE="$2"; shift 2 ;;
        -h|--help)      usage; exit 0 ;;
        *)              die "不認得的參數:$1(請看 --help)" ;;
    esac
done

conf_get() { sed -n "s/^$1=//p" "$CONFIG" | tail -n1 | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'; }

[ -f "$MKHOME" ] || die "找不到 $MKHOME"
if [ -z "$CONFIG" ] && [ -f "$SELF_DIR/../onboard/onboard.conf" ]; then
    CONFIG="$SELF_DIR/../onboard/onboard.conf"
fi
if [ -n "$CONFIG" ]; then
    [ -r "$CONFIG" ] || die "讀不到設定檔 $CONFIG"
    [ -n "$NAS" ] || NAS="$(conf_get NAS_SSH)"
    [ -n "$BIND_USER" ] || BIND_USER="$(conf_get SCAN_USER)"
fi
[ -n "$NAS" ] || NAS="$CFG_NAS"
[ -n "$NAS" ] || die "要給 --nas,或在設定檔寫 NAS_SSH(NAS 的 ssh 名稱)"
[[ "$NAS" =~ ^[A-Za-z0-9_][A-Za-z0-9._@-]*$ ]] || die "NAS 位址不正確:$NAS"
[ -z "$BIND_USER" ] || valid_name "$BIND_USER" || die "查詢帳號名稱不正確:$BIND_USER"
[ -n "$IMAGE" ] || IMAGE="$CFG_IMAGE"
[[ "$IMAGE" =~ ^[A-Za-z0-9][A-Za-z0-9._/:@-]*$ ]] || die "映像名稱不正確:$IMAGE"
entries=(); names=(); declare -A seen=()
add_entry() {
    local n="$1" u="$2" g="$3"
    if [ -n "${seen[$n]:-}" ]; then
        [ "${seen[$n]}" = "$u:$g" ] || die "同一個帳號 $n 給了不同的 uid/gid(${seen[$n]} 與 $u:$g)"
        return 0
    fi
    seen[$n]="$u:$g"; entries+=(--entry "$n:$u:$g"); names+=("$n")
}
for e in "${GIVEN[@]}"; do
    IFS=: read -r _n _u _g _x <<< "$e"
    valid_name "$_n" && valid_id "$_u" && valid_id "$_g" && [ "$_u" != 0 ] && [ -z "$_x" ] \
        || die "--entry 格式不正確:$e(要 帳號:uid:gid)"
    add_entry "$_n" "$_u" "$_g"
done
clean=()
for u in "${USERS[@]}"; do
    u="$(trim "$u")"
    [ -n "$u" ] || continue
    valid_name "$u" || die "帳號名稱不正確:$u"
    clean+=("$u")
done
[ ${#clean[@]} -gt 0 ] || [ ${#entries[@]} -gt 0 ] || die "要給 --user 或 --entry"
USERS=("${clean[@]}")

bad=()
if [ ${#USERS[@]} -gt 0 ]; then
    [ -n "$BIND_USER" ] || die "要給 --bind-user,或在設定檔寫 SCAN_USER"
    if [ -n "$PW_FILE" ]; then
        [ -f "$PW_FILE" ] && [ -r "$PW_FILE" ] || die "讀不到 $PW_FILE"
        [ "$(( 0$(stat -c %a "$PW_FILE") & 077 ))" -eq 0 ] || die "$PW_FILE 其他人可以讀,請 chmod 600"
        pw="$(head -n1 "$PW_FILE" | tr -d '\r\n')"
    else
        [ -t 0 ] || die "需要互動式終端機,或用 --bind-pw-file"
        [ -t 1 ] && printf '\e[?1004l'
        while read -r -t 0.05 -n 4096 _t 2>/dev/null; do :; done
        IFS= read -rsp "${BIND_USER} 的密碼:" pw; echo
        pw="${pw//$'\e[I'/}"; pw="${pw//$'\e[O'/}"
    fi
    [ -n "$pw" ] || die "查詢帳號密碼是空的"

    LOOKUP='set -eu
umask 077
f=$(mktemp)
cleanup() { rm -f "$f"; }
trap cleanup EXIT
trap "cleanup; exit 130" INT TERM HUP
head -n1 | tr -d "\r\n" > "$f"
base=$(/sbin/getcfg "LDAP Server" base)
[ -n "$base" ] || exit 4
bu=$1; shift
for u in "$@"; do
    r=$(LDAPTLS_REQCERT=never ldapsearch -LLL -x -H ldaps://127.0.0.1 -D "uid=$bu,ou=people,$base" -y "$f" -b "ou=people,$base" -s one "(&(objectClass=posixAccount)(uid=$u))" uid uidNumber gidNumber) || exit 3
    n=$(printf "%s\n" "$r" | grep -c "^dn: " || true)
    lu=$(printf "%s\n" "$r" | sed -n "s/^uid: //p")
    uid=$(printf "%s\n" "$r" | sed -n "s/^uidNumber: //p")
    gid=$(printf "%s\n" "$r" | sed -n "s/^gidNumber: //p")
    if [ "$n" = 1 ] && [ "$lu" = "$u" ]; then echo "$u ${uid:--} ${gid:--}"; else echo "$u - -"; fi
done'

    log "在 ${NAS} 查詢 ${#USERS[@]} 個帳號的 uid"
    if ! found="$(printf '%s\n' "$pw" | ssh -T "$NAS" "sh -c '$LOOKUP' lookup $BIND_USER ${USERS[*]}")"; then
        pw=""
        die "LDAP 查詢失敗(查詢帳號密碼錯誤、LDAP 伺服器沒有啟動,或 ssh 連不上)"
    fi
    pw=""

    for u in "${USERS[@]}"; do
        uid=""; gid=""
        while read -r _n _u _g; do
            [ "$_n" = "$u" ] && { uid="$_u"; gid="$_g"; break; }
        done <<< "$found"
        if valid_id "$uid" && valid_id "$gid" && [ "$uid" != 0 ]; then
            add_entry "$u" "$uid" "$gid"
        else
            bad+=("$u:LDAP 找不到這個帳號(或不只一筆、大小寫不同)")
        fi
    done
fi

out=""; rc=0
if [ ${#entries[@]} -gt 0 ]; then
    CREATE='set -eu
D=$(command -v docker 2>/dev/null || true)
[ -n "$D" ] || for c in /share/*/.qpkg/container-station/bin/docker; do [ -x "$c" ] && D=$c && break; done
[ -n "$D" ] || { echo "找不到 docker" >&2; exit 5; }
H=$(readlink -f /share/homes)
[ -d "$H" ] || { echo "找不到 /share/homes" >&2; exit 5; }
img=$1; shift
exec "$D" run -i --rm --pull=never --network none -v "$H:/h" "$img" python3 - --homes /h "$@"'
    if [ "$action" = 刪除 ]; then entries=(--remove "${entries[@]}"); fi
    log "在 ${NAS} ${action}家目錄"
    out="$(ssh -T "$NAS" "sh -c '$CREATE' create $IMAGE ${entries[*]}" < "$MKHOME")" || rc=$?
    [ -z "$out" ] || printf '%s\n' "$out"
fi

echo; log "結果"
kept=""
for u in "${names[@]}"; do
    if grep -Fqx -- "created $u" <<< "$out"; then echo "  建立    $u"
    elif grep -Fqx -- "exists $u" <<< "$out"; then echo "  已存在  $u"
    elif grep -Fqx -- "removed $u" <<< "$out"; then echo "  刪除    $u"
    elif grep -Fqx -- "absent $u" <<< "$out"; then echo "  不存在  $u"
    elif line="$(grep -F -- "kept $u:" <<< "$out")"; then kept=1; echo "  保留    ${line#kept }"
    else bad+=("$u:NAS 沒有回報結果")
    fi
done
for x in "${bad[@]}"; do echo "  失敗    $x"; done
if [ "$rc" -eq 255 ]; then echo "  失敗    ssh 連線失敗"
elif [ "$rc" -ne 0 ] && { [ "$rc" -ne 1 ] || [ -z "$kept" ]; }; then echo "  失敗    ${action}家目錄的容器結束碼 $rc"
fi
[ ${#bad[@]} -eq 0 ] && [ "$rc" -eq 0 ]
