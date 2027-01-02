#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
用法:bash ldap-user.sh [共用選項] <子命令> [參數]

管理 NAS 上的 LDAP 帳號與群組。在自己的電腦上執行(要有 ldap-utils、python3),
用 LDAP 管理員帳號直接改 NAS 的 LDAP。NAS 網頁的「建立使用者」也可以新增帳號，需要腳本化
或批次處理時用這支。

子命令
  add       --user 帳號 [--group 群組,...] [--password-file 檔案]
            新增帳號(屬性和 QTS 建立的一樣，含 SMB 用的密碼雜湊),加入所有帳號的主要群組
            與 --group 指定的群組，再建立 NAS 家目錄。帳號已經存在時只補群組。
  del       --user 帳號 [--backup-dir 資料夾]
            刪除帳號：先把帳號與它所在的群組匯出成 ldif 備份，再移出所有群組、刪除帳號。
            不存在就跳過。NAS 家目錄與節點上的資料不動。
  restore   --backup 檔案
            從 del 的 ldif 備份(權限 600 或 400)還原帳號與群組成員，不動 NAS 家目錄。
  passwd    --user 帳號 [--password-file 檔案]
            重設密碼(節點登入、NAS、SMB、Wi-Fi 用同一組)。
  group-create --group 名稱   建立空群組，搭配 --dry-run 預覽 GID 與 SID
  group-add --group 群組 --user 帳號[,帳號...]   加進群組;已經在群組的人跳過
  group-del --group 群組 --user 帳號[,帳號...]   移出群組;不在群組的人跳過
  list      [--group 群組]   沒給群組：列出所有帳號與群組;有給：列出群組成員

共用選項
  --nas HOST            NAS 的 IP 或名稱(必填)
  --domain DOMAIN       LDAP 網域，例如 example.com(必填)
  --admin-dn DN         LDAP 管理員 DN,預設 cn=admin,<網域的 dc>
  --admin-pw-file FILE  管理員密碼檔(權限 600);沒給就執行時輸入
  --password-file FILE  帳號的新密碼檔(權限 600);沒給就執行時輸入兩次
  --everyone-group NAME 所有帳號都在的主要群組，預設 Domain Users
  --backup-dir DIR      del 的備份位置，預設 ~/.local/share/nas_setup/ldap-backup
  --home-ssh HOST       建家目錄時 SSH 到 NAS 用的名稱，預設同 --nas
  --bind-user NAME      查詢用的 LDAP 帳號，沒有預設值，由參數或站點設定檔的 SCAN_USER 指定。
                        add 這個帳號時只放主要群組、不建家目錄、不能加群組，已經存在就不動;del 不能刪它
  --bind-pw-file FILE   查詢帳號的密碼檔(600);沒給就由家目錄步驟詢問
  --no-home             add 之後不建立 NAS 家目錄
  --port PORT           LDAPS 埠，預設 636
  --tls-reqcert MODE    demand|hard,預設 hard;CA 讀 /etc/ssl/nas-ldap-ca.pem,
                        其他路徑用環境變數 LDAPTLS_CACERT
  --dry-run             只顯示會做什麼，不修改
  --yes                 不問確認
  -h, --help            顯示這份說明

改完群組後，節點上要等 sssd 快取過期，或在節點上執行 sudo sss_cache -E 立即生效。
EOF
}

die()  { echo "錯誤:$*" >&2; exit 1; }
msg() { case "${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}" in zh*) printf '%s' "$1" ;; *) printf '%s' "$2" ;; esac; }
warn() { echo "警告:$*" >&2; }
log()  { echo "==> $*"; }

SELF_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ACTION=""; NAS=""; DOMAIN=""; GROUP=""; USERS=(); GROUPS_ARG=(); ADMIN_DN=""; PW_FILE=""; UPW_FILE=""
EVERYONE="Domain Users"; BACKUP=""; BACKUP_DIR="${HOME}/.local/share/nas_setup/ldap-backup"
HOME_SSH=""; BIND_USER=""; BIND_PW_FILE=""; NO_HOME=0; IS_BIND=0
PORT=636; TLS=hard; DRY=0; YES=0; WORK=""
LAB_CA="${LDAPTLS_CACERT:-/etc/ssl/nas-ldap-ca.pem}"

cleanup() { [ -z "$WORK" ] || rm -rf "$WORK"; }
trap cleanup EXIT

valid_user()  { [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]]; }
valid_group() { [[ "$1" =~ ^[A-Za-z0-9_]([A-Za-z0-9._\ -]*[A-Za-z0-9._-])?$ ]]; }
split_add() { local -n _arr="$1"; local _x; IFS=, read -ra _x <<< "$2"; _arr+=("${_x[@]}"); }

conf_get() { sed -n "s/^$1=//p" "$CONFIG" | tail -n1 | tr -d '\r'; }

parse() {
    local group_arg=""
    while [ $# -gt 0 ]; do
        case "$1" in
            add|del|restore|passwd|group-create|group-add|group-del|list)
                [ -z "$ACTION" ] || die "只能指定一個子命令"; ACTION="$1"; shift ;;
            --nas)            NAS="${2:?--nas 要給值}"; shift 2 ;;
            --domain)         DOMAIN="${2:?--domain 要給值}"; shift 2 ;;
            --user)           split_add USERS "${2:?--user 要給值}"; shift 2 ;;
            --group)          group_arg="${2:?--group 要給值}"; split_add GROUPS_ARG "$group_arg"; shift 2 ;;
            --admin-dn)       ADMIN_DN="${2:?--admin-dn 要給值}"; shift 2 ;;
            --admin-pw-file)  PW_FILE="${2:?--admin-pw-file 要給值}"; shift 2 ;;
            --password-file)  UPW_FILE="${2:?--password-file 要給值}"; shift 2 ;;
            --everyone-group) EVERYONE="${2:?--everyone-group 要給值}"; shift 2 ;;
            --backup)         BACKUP="${2:?--backup 要給值}"; shift 2 ;;
            --backup-dir)     BACKUP_DIR="${2:?--backup-dir 要給值}"; shift 2 ;;
            --home-ssh)       HOME_SSH="${2:?--home-ssh 要給值}"; shift 2 ;;
            --bind-user)      BIND_USER="${2:?--bind-user 要給值}"; shift 2 ;;
            --bind-pw-file)   BIND_PW_FILE="${2:?--bind-pw-file 要給值}"; shift 2 ;;
            --no-home)        NO_HOME=1; shift ;;
            --port)           PORT="${2:?--port 要給值}"; shift 2 ;;
            --tls-reqcert)    TLS="${2:?--tls-reqcert 要給值}"; shift 2 ;;
            --dry-run)        DRY=1; shift ;;
            --yes|-y)         YES=1; shift ;;
            -h|--help)        usage; exit 0 ;;
            *)                die "不認得的參數:$1(看 --help)" ;;
        esac
    done
    [ -n "$ACTION" ] || { usage >&2; exit 1; }
    [ -n "$NAS" ] || die "要給 --nas"
    [ -n "$DOMAIN" ] || die "要給 --domain"
    [[ "$PORT" =~ ^[0-9]+$ ]] || die "--port 要是數字"
    case "$TLS" in demand|hard) ;; *) die "--tls-reqcert 只能是 demand|hard" ;; esac
    [ -r "$LAB_CA" ] || die "$(msg "讀不到實驗室 LDAP CA:${LAB_CA}(用 install-ldap-ca.sh 安裝,或設 LDAPTLS_CACERT),沒有修改任何東西" \
        "cannot read the lab LDAP CA: ${LAB_CA} (install it with install-ldap-ca.sh or set LDAPTLS_CACERT); nothing was changed")"
    local u g
    for u in "${USERS[@]}"; do valid_user "$u" || die "帳號名稱只能有英數字和 . _ -:$u"; done
    for g in "${GROUPS_ARG[@]}"; do valid_group "$g" || die "群組名稱不合法:$g"; done
    case "$ACTION" in
        restore)
            [ -n "$BACKUP" ] || die "restore 要給 --backup"
            [ ${#USERS[@]} -eq 0 ] && [ ${#GROUPS_ARG[@]} -eq 0 ] || die "restore 從備份檔讀取帳號與群組，不能給 --user 或 --group" ;;
        add|del|passwd) [ ${#USERS[@]} -eq 1 ] || die "${ACTION} 要給一個 --user" ;;
        group-create)
            [ ${#GROUPS_ARG[@]} -eq 1 ] || die "group-create 要給一個 --group"
            (LC_ALL=C; valid_group "$group_arg") || die "群組名稱不合法" ;;
        group-add|group-del)
            [ ${#GROUPS_ARG[@]} -eq 1 ] || die "${ACTION} 要給一個 --group"
            [ ${#USERS[@]} -gt 0 ] || die "${ACTION} 要給 --user" ;;
        list) [ ${#GROUPS_ARG[@]} -le 1 ] || die "list 最多一個 --group" ;;
    esac
    [ ${#GROUPS_ARG[@]} -eq 0 ] || GROUP="${GROUPS_ARG[0]}"
    [[ "$DOMAIN" == *.* ]] || DOMAIN="${DOMAIN}.com"
    BASE="dc=${DOMAIN//./,dc=}"
    PEOPLE="ou=people,${BASE}"; GROUPS_OU="ou=group,${BASE}"
    [ -n "$ADMIN_DN" ] || ADMIN_DN="cn=admin,${BASE}"
    [ -n "$HOME_SSH" ] || HOME_SSH="$NAS"
    valid_group "$EVERYONE" || die "--everyone-group 不合法:$EVERYONE"
    local CONFIG="$SELF_DIR/../onboard/onboard.conf"
    if [ -z "$BIND_USER" ] && [ -f "$CONFIG" ]; then
        [ -r "$CONFIG" ] || die "讀不到設定檔 $CONFIG"
        BIND_USER="$(conf_get SCAN_USER)"
    fi
    [ -z "$BIND_USER" ] || valid_user "$BIND_USER" || die "--bind-user 或 SCAN_USER 不合法:$BIND_USER"
    if [ "$ACTION" = restore ]; then
        read_backup
    elif [ -n "$BACKUP" ]; then
        die "--backup 只能用於 restore"
    fi
    if [ "$ACTION" = add ] || [ "$ACTION" = del ] || [ "$ACTION" = restore ]; then
        local r; for r in root admin administrator guest nobody; do
            [ "${USERS[0],,}" != "${r,,}" ] || die "${USERS[0]} 是保留名稱，不能用 ${ACTION}"
        done
        if [ "${USERS[0],,}" = "${BIND_USER,,}" ]; then
            [ "$ACTION" = add ] || die "${USERS[0]} 是查詢帳號，不能用 ${ACTION}"
            [ ${#GROUPS_ARG[@]} -eq 0 ] || die "${USERS[0]} 是查詢帳號，不能加群組"
            IS_BIND=1; NO_HOME=1
        fi
    fi
}

check_file() {
    local label="${2:-密碼檔}"
    [ -f "$1" ] && [ -r "$1" ] || die "讀不到${label}:$1"
    case "$(stat -c %a -- "$1")" in 600|400) ;; *) die "${label}權限要是 600 或 400(chmod 600 $1)" ;; esac
}

read_secret() {
    local _v
    IFS= read -rsp "$2" _v || die "沒有讀到密碼"; echo >&2
    _v="${_v//$'\e[I'/}"; _v="${_v//$'\e[O'/}"
    printf -v "$1" '%s' "$_v"
}

prepare_admin_pw() {
    [ -t 1 ] && printf '\e[?1004l'
    if [ -n "$PW_FILE" ]; then
        check_file "$PW_FILE"
        ( umask 077; head -n1 "$PW_FILE" | tr -d '\r\n' > "$WORK/apw" )
    else
        local p; read_secret p "LDAP 管理員(${ADMIN_DN})密碼:"
        [ -n "$p" ] || die "沒有輸入密碼"
        ( umask 077; printf '%s' "$p" > "$WORK/apw" ); unset p
    fi
}

prepare_user_pw() {
    if [ -n "$UPW_FILE" ]; then
        check_file "$UPW_FILE"
        ( umask 077; head -n1 "$UPW_FILE" | tr -d '\r\n' > "$WORK/upw" )
    else
        local a b
        read_secret a "$1 的新密碼:"
        read_secret b "再輸入一次:"
        [ "$a" = "$b" ] || die "兩次密碼不一樣，沒有修改"
        ( umask 077; printf '%s' "$a" > "$WORK/upw" ); unset a b
    fi
    [ -s "$WORK/upw" ] || die "密碼不能是空的"
    local h; h="$(python3 -I "$SELF_DIR/ldap-hash.py" < "$WORK/upw")" || die "算不出密碼雜湊"
    mapfile -t HASH <<< "$h"
    [ ${#HASH[@]} -eq 2 ] || die "算不出密碼雜湊"
}

ld() { local c="$1"; shift; LDAPTLS_REQCERT="$TLS" LDAPTLS_CACERT="$LAB_CA" "$c" -x -H "ldaps://${NAS}:${PORT}" -D "$ADMIN_DN" -y "$WORK/apw" "$@"; }
q() { local o; o="$(ld ldapsearch -LLL -o ldif-wrap=no "$@")" || die "查詢 LDAP 失敗(連線中斷或權限不足),${QUERY_STATUS:-沒有修改}"; printf '%s\n' "$o"; }
modify() { [ "$DRY" -eq 1 ] && return 0; ld ldapmodify >/dev/null; }

vals() {
    local a="$1" l
    while IFS= read -r l; do
        case "$l" in
            "$a: "*)  printf '%s\n' "${l#"$a: "}" ;;
            "$a:: "*) printf '%s' "${l#"$a:: "}" | base64 -d || return 1; echo ;;
        esac
    done
}

ldif_line() {
    if [[ "$2" =~ ^[[:print:]]*$ ]] && [[ "$2" != [\ :\<]* ]] && LC_ALL=C grep -q '^[ -~]*$' <<< "$2"; then
        printf '%s: %s\n' "$1" "$2"
    else
        printf '%s:: %s\n' "$1" "$(printf '%s' "$2" | base64 -w0)"
    fi
}

confirm() {
    echo "$1"
    if [ "$DRY" -eq 1 ]; then log "--dry-run:不修改"; exit 0; fi
    [ "$YES" -eq 1 ] && return 0
    local a; read -rp "確定修改？輸入 y 繼續:" a || true
    [ "$a" = y ] || die "已取消，沒有修改"
}

check_bind() { ld ldapsearch -LLL -b "$BASE" -s base "(objectClass=*)" dn >/dev/null 2>&1 || die "LDAP 登入失敗(管理員密碼錯誤或連不到 ${NAS}:${PORT})"; }

lookup_user() {
    local o n
    o="$(q -b "$PEOPLE" "(&(objectClass=posixAccount)(uid=$1))" dn uid uidNumber)"
    n="$(vals dn <<< "$o" | grep -c . || true)"
    [ "$n" -le 1 ] || die "帳號 $1 對到不只一筆"
    U_DN="$(vals dn <<< "$o")"; U_UID="$(vals uid <<< "$o" | head -n1)"; U_NUM="$(vals uidNumber <<< "$o" | head -n1)"
}

lookup_group() {
    local o n
    o="$(q -b "$GROUPS_OU" "(&(objectClass=posixGroup)(cn=$1))" dn memberUid gidNumber)"
    n="$(vals dn <<< "$o" | grep -c . || true)"
    [ "$n" -eq 1 ] || die "LDAP 沒有群組 $1(或對到不只一筆)"
    G_DN="$(vals dn <<< "$o")"
    G_GID="$(vals gidNumber <<< "$o" | head -n1)"
    G_MEMBERS="$(vals memberUid <<< "$o")"
}

in_list() { grep -qxF -- "$2" <<< "$1"; }

member_change() {
    local op="$1" dn="$2" label="$3"; shift 3
    { ldif_line dn "$dn"; echo "changetype: modify"; echo "${op}: memberUid"
      local u; for u in "$@"; do echo "memberUid: ${u}"; done; } | modify || die "修改群組 ${label} 失敗"
}

do_group() {
    local op="$1" g="$GROUP" u todo=()
    if [ "$op" = delete ] && [ "${g,,}" = "${EVERYONE,,}" ]; then
        die "${g} 是所有帳號都在的主要群組，不能移出;要停用帳號請用 del"
    fi
    lookup_group "$g"
    for u in "${USERS[@]}"; do
        lookup_user "$u"
        if [ -z "$U_DN" ]; then
            [ "$op" = add ] && die "LDAP 沒有帳號 ${u}"
            if in_list "$G_MEMBERS" "$u"; then todo+=("$u"); else log "${u} 不在 ${g},跳過"; fi
            continue
        fi
        if [ "$op" = add ]; then
            if in_list "$G_MEMBERS" "$U_UID"; then log "${U_UID} 已經在 ${g},跳過"; else todo+=("$U_UID"); fi
        else
            if in_list "$G_MEMBERS" "$U_UID"; then todo+=("$U_UID"); else log "${U_UID} 不在 ${g},跳過"; fi
        fi
    done
    [ ${#todo[@]} -gt 0 ] || { log "沒有要改的"; return 0; }
    local verb; [ "$op" = add ] && verb="加進" || verb="移出"
    confirm "將把 ${todo[*]} ${verb}群組 ${g}"
    member_change "$op" "$G_DN" "$g" "${todo[@]}"
    lookup_group "$g"
    for u in "${todo[@]}"; do
        if [ "$op" = add ]; then in_list "$G_MEMBERS" "$u" || die "${u} 沒有出現在 ${g}"
        else ! in_list "$G_MEMBERS" "$u" || die "${u} 仍在 ${g}"; fi
    done
    log "完成:${todo[*]} 已${verb} ${g}。節點上執行 sudo sss_cache -E 可立即生效"
}

missing_groups() {
    local u="$1" g; shift
    MISSING=(); MISSING_DN=()
    for g in "$@"; do
        lookup_group "$g"
        in_list "$G_MEMBERS" "$u" || { MISSING+=("$g"); MISSING_DN+=("$G_DN"); }
    done
}

add_missing() {
    local u="$1" i
    for i in "${!MISSING[@]}"; do
        member_change add "${MISSING_DN[$i]}" "${MISSING[$i]}" "$u"
        log "${u} 加進 ${MISSING[$i]}"
    done
}

next_free() {
    local n="$1"; shift
    local -A used=(); local x
    for x in "$@"; do [ -z "$x" ] || used[$x]=1; done
    while [ -n "${used[$n]:-}" ]; do n=$((n + 1)); done
    echo "$n"
}

cas() {
    local dn="$1" a="$2" old="$3" new="$4"
    printf 'dn: %s\nchangetype: modify\ndelete: %s\n%s: %s\n-\nadd: %s\n%s: %s\n' "$dn" "$a" "$a" "$old" "$a" "$a" "$new" \
        | modify || die "更新 ${dn} 的 ${a} 失敗${5:-(可能同時有人在建帳號，也可能是權限或連線問題),沒有建立帳號，請重跑}"
}

pool_gid() {
    local o gid
    o="$(q -b "cn=$1,ou=idpoolconf,$BASE" -s base "(objectClass=*)" gidNumber)" || exit 1
    gid="$(vals gidNumber <<< "$o")"
    [[ "$gid" =~ ^(0|[1-9][0-9]*)$ ]] || die "讀不到 $1 的 gidNumber"
    echo "$gid"
}

do_group_create() {
    local gid min_gid max_gid dom dom_dn sid rid used dn filter result
    local pool="ou=idpoolconf,${BASE,,}" cas_error="(可能同時有人取號，也可能是權限或連線問題)，請重新確認編號"
    gid="$(pool_gid curid)"
    min_gid="$(pool_gid minid)"
    max_gid="$(pool_gid maxid)"
    (( min_gid <= gid && gid <= max_gid )) || die "GID $gid 超出範圍"

    dom="$(q -b "$BASE" "(objectClass=sambaDomain)" sambaSID sambaNextUserRid)"
    dom_dn="$(vals dn <<< "$dom")"
    [[ -n "$dom_dn" && "$dom_dn" != *$'\n'* ]] || die "LDAP 必須恰有一筆 sambaDomain"
    sid="$(vals sambaSID <<< "$dom")"
    rid="$(vals sambaNextUserRid <<< "$dom")"
    [[ "$sid" =~ ^S-[0-9]+(-[0-9]+)+$ && "$rid" =~ ^(0|[1-9][0-9]*)$ ]] || die "讀不到 sambaDomain 的 SID 與 sambaNextUserRid"
    sid="$sid-$rid"
    used="$(q -b "$BASE" "(|(cn=$GROUP)(uid=$GROUP)(sambaSID=$sid))" dn)"
    [ -z "$used" ] || die "名稱 $GROUP、GID $gid 或 SID $sid 已被使用"
    used="$(q -b "$BASE" "(gidNumber=$gid)" dn)"
    used="$(vals dn <<< "$used")"
    while IFS= read -r dn; do
        case "${dn,,}" in
            ""|"cn=curid,$pool"|"cn=minid,$pool"|"cn=maxid,$pool") continue ;;
            *) die "名稱 $GROUP、GID $gid 或 SID $sid 已被使用" ;;
        esac
    done <<< "$used"

    confirm "將建立空群組 $GROUP（GID $gid、SID $sid）"
    cas "cn=curid,ou=idpoolconf,$BASE" gidNumber "$gid" "$((gid + 1))" "$cas_error"
    cas "$dom_dn" sambaNextUserRid "$rid" "$((rid + 1))" "(可能同時有人取號，也可能是權限或連線問題)，GID $gid 已取用，沒有建立群組，請重跑"
    dn="cn=$GROUP,$GROUPS_OU"
    ld ldapadd >/dev/null <<EOF || die "建立群組失敗，GID $gid 與 RID $rid 已取用"
dn: $dn
objectClass: top
objectClass: posixGroup
objectClass: sambaGroupMapping
objectClass: sambaIdmapEntry
objectClass: apple-group
cn: $GROUP
gidNumber: $gid
sambaGroupType: 2
sambaSID: $sid
displayName: $GROUP
EOF
    filter="(&(objectClass=top)(objectClass=posixGroup)(objectClass=sambaGroupMapping)(objectClass=sambaIdmapEntry)(objectClass=apple-group)"
    filter+="(cn=$GROUP)(gidNumber=$gid)(sambaGroupType=2)(sambaSID=$sid)(displayName=$GROUP)(!(memberUid=*)))"
    result="$(ld ldapsearch -LLL -b "$dn" -s base "$filter" dn)" || die "建立後無法確認群組 $GROUP"
    [ -n "$result" ] || die "建立後查不到符合預期的群組 $GROUP"
    log "已建立空群組 $GROUP"
}

pw_ldif() {
    local dn="$1" now days
    now="$(date +%s)"; days=$((now / 86400))
    ldif_line dn "$dn"; echo "changetype: modify"
    echo "replace: sambaNTPassword"; echo "sambaNTPassword: ${HASH[0]}"; echo "-"
    echo "replace: sambaLMPassword"; [ "${HASH[1]}" = "-" ] || echo "sambaLMPassword: ${HASH[1]}"; echo "-"
    echo "replace: sambaPwdLastSet"; echo "sambaPwdLastSet: ${now}"; echo "-"
    echo "replace: shadowLastChange"; echo "shadowLastChange: ${days}"
}

run_home() {
    local u="$1" uidn="$2" gid="$3"
    [ "$NO_HOME" -eq 0 ] || { log "略過 NAS 家目錄(--no-home)"; return 0; }
    local h="$SELF_DIR/init-nas-home.sh"
    if [ ! -f "$h" ]; then
        warn "找不到 init-nas-home.sh,NAS 家目錄沒有建立;之後手動建立"
        return 0
    fi
    local help; help="$(bash "$h" --help 2>/dev/null || true)"
    local args=(--nas "$HOME_SSH")
    if grep -q -- '--entry' <<< "$help"; then
        args+=(--entry "${u}:${uidn}:${gid}")
    elif grep -q -- '--bind-user' <<< "$help"; then
        args+=(--user "$u")
        [ -z "$BIND_USER" ] || args+=(--bind-user "$BIND_USER")
        [ -z "$BIND_PW_FILE" ] || args+=(--bind-pw-file "$BIND_PW_FILE")
    else
        args+=(--user "$u")
    fi
    log "建立 NAS 家目錄:bash init-nas-home.sh ${args[*]}"
    bash "$h" "${args[@]}" || warn "NAS 家目錄沒有建立成功，帳號已建立;修好後重跑:bash ${h} ${args[*]}"
}

do_add() {
    local u="${USERS[0]}" g
    local -a want=("$EVERYONE" "${GROUPS_ARG[@]}")
    for g in "${want[@]}"; do lookup_group "$g"; done
    lookup_user "$u"
    if [ -n "$U_DN" ] && [ "$IS_BIND" = 1 ]; then
        log "${U_UID} 已經存在，查詢帳號不動(要改密碼用 passwd)"
        return 0
    fi
    if [ -n "$U_DN" ]; then
        log "${U_UID} 已經存在，不重建，只確認群組(密碼不變;要改用 passwd)"
        missing_groups "$U_UID" "${want[@]}"
        [ ${#MISSING[@]} -gt 0 ] || { log "群組都已經在了"; return 0; }
        confirm "將把 ${U_UID} 加進群組:${MISSING[*]}"
        add_missing "$U_UID"
        return 0
    fi
    lookup_group "$EVERYONE"
    local egid="$G_GID"
    [[ "$egid" =~ ^[0-9]+$ ]] || die "讀不到 ${EVERYONE} 的 gidNumber"
    prepare_user_pw "$u"
    local cur_dn="cn=curid,ou=idpoolconf,${BASE}" o cur
    o="$(q -b "$cur_dn" -s base "(objectClass=*)" uidNumber)"
    cur="$(vals uidNumber <<< "$o")"
    [[ "$cur" =~ ^[0-9]+$ ]] || die "讀不到 ${cur_dn} 的 uidNumber"
    o="$(q -b "$PEOPLE" "(objectClass=posixAccount)" uidNumber)"
    local -a uids; mapfile -t uids < <(vals uidNumber <<< "$o")
    local uidn; uidn="$(next_free "$cur" "${uids[@]}")"
    local dom dom_dn sid rid0
    dom="$(q -b "$BASE" "(objectClass=sambaDomain)" sambaSID sambaNextUserRid)"
    dom_dn="$(vals dn <<< "$dom" | head -n1)"
    sid="$(vals sambaSID <<< "$dom" | head -n1)"
    rid0="$(vals sambaNextUserRid <<< "$dom" | head -n1)"
    if [ -z "$dom_dn" ] || ! [[ "$sid" =~ ^S-[0-9-]+$ ]] || ! [[ "$rid0" =~ ^[0-9]+$ ]]; then die "讀不到 sambaDomain 的 SID 與 sambaNextUserRid"; fi
    o="$(q -b "$BASE" "(sambaSID=${sid}-*)" sambaSID)"
    local -a rids; mapfile -t rids < <(vals sambaSID <<< "$o" | sed -n "s/^${sid}-//p")
    local rid; rid="$(next_free "$rid0" "${rids[@]}")"
    local dn="uid=${u},${PEOPLE}"
    confirm "將建立 ${u}(uid ${uidn}、SID ${sid}-${rid}),群組:${want[*]}"
    cas "$cur_dn" uidNumber "$cur" "$((uidn + 1))"
    cas "$dom_dn" sambaNextUserRid "$rid0" "$((rid + 1))"
    local now days; now="$(date +%s)"; days=$((now / 86400))
    {
        echo "dn: ${dn}"
        local oc; for oc in top posixAccount shadowAccount person organizationalPerson inetOrgPerson sambaSamAccount sambaIdmapEntry apple-user; do echo "objectClass: ${oc}"; done
        echo "cn: ${u}"; echo "sn: ${u}"; echo "uid: ${u}"; echo "displayName: ${u}"
        echo "uidNumber: ${uidn}"; echo "gidNumber: ${egid}"
        echo "homeDirectory: /home/${u}"
        echo "shadowLastChange: ${days}"; echo "shadowMin: 0"; echo "shadowMax: 99999"; echo "shadowWarning: 7"
        echo "shadowExpire: -1"; echo "shadowInactive: 0"; echo "shadowFlag: 0"
        echo "sambaSID: ${sid}-${rid}"
        echo "sambaNTPassword: ${HASH[0]}"
        [ "${HASH[1]}" = "-" ] || echo "sambaLMPassword: ${HASH[1]}"
        echo "sambaPasswordHistory: 0000000000000000000000000000000000000000000000000000000000000000"
        echo "sambaPwdLastSet: ${now}"; echo "sambaAcctFlags: [U          ]"; echo "sambaKickoffTime: 0"
    } | ld ldapadd >/dev/null || die "建立帳號失敗(uid ${uidn}、RID ${rid} 已用掉，不影響其他帳號),沒有建立 ${u}"
    ld ldappasswd -T "$WORK/upw" "$dn" >/dev/null || die "${u} 已建立但登入密碼沒設好：執行 passwd --user ${u} 重設，再重跑 add 補群組"
    rm -f "$WORK/upw"
    missing_groups "$u" "${want[@]}"
    add_missing "$u"
    log "完成：已建立 ${u}"
    run_home "$u" "$uidn" "$egid"
}

do_del() {
    local u="${USERS[0]}"
    lookup_user "$u"
    [ -n "$U_DN" ] || { log "${u} 不存在，跳過"; return 0; }
    local name="$U_UID" dn="$U_DN" uidn="$U_NUM" ue ge
    ue="$(q -b "$dn" -s base "(objectClass=*)" '*')"
    ge="$(q -b "$GROUPS_OU" "(&(objectClass=posixGroup)(memberUid=${name}))" '*')"
    local -a gdn gcn
    mapfile -t gdn < <(vals dn <<< "$ge")
    mapfile -t gcn < <(vals cn <<< "$ge")
    [ "${#gdn[@]}" -eq "${#gcn[@]}" ] || die "群組資料解析不一致，沒有刪除"
    [ -n "${gdn[0]:-}" ] || gdn=()
    [ -n "${gcn[0]:-}" ] || gcn=()
    confirm "將刪除 ${name}(${dn}),並移出群組:${gcn[*]:-無}"
    ( umask 077; mkdir -p "$BACKUP_DIR" ) 2>/dev/null || die "無法建立備份資料夾 ${BACKUP_DIR},沒有刪除"
    local f; f="$(umask 077; mktemp "${BACKUP_DIR}/${name}-$(date +%Y%m%d-%H%M%S)-XXXX.ldif" 2>/dev/null)" || die "無法在 ${BACKUP_DIR} 建立備份檔，沒有刪除"
    printf '%s\n\n%s\n' "$ue" "$ge" > "$f" || die "無法寫入備份 ${f},沒有刪除"
    [ "$(vals dn < "$f" | grep -cxF -- "$dn")" -eq 1 ] || die "備份內容不完整，沒有刪除"
    log "備份:${f}"
    local i; for i in "${!gdn[@]}"; do member_change delete "${gdn[$i]}" "${gcn[$i]}" "$name"; done
    ge="$(q -b "$GROUPS_OU" "(&(objectClass=posixGroup)(memberUid=${name}))" dn)"
    [ -z "$(vals dn <<< "$ge")" ] || die "${name} 還在某些群組裡(可能同時有人加入),沒有刪除帳號;重跑 del"
    ld ldapdelete "$dn" || die "刪除帳號失敗(已移出群組，備份在 ${f})"
    log "完成：已刪除 ${name}(uid ${uidn})。NAS 家目錄沒有動"
    log "節點上的家目錄、linger、rootless docker 等殘留請用 cleanup-ldap-user.sh 清除"
}

read_backup() {
    check_file "$BACKUP" 備份檔
    python3 -I - "$BACKUP" "$PEOPLE" "$GROUPS_OU" "$WORK/account" > "$WORK/info" <<'PY' || die "備份檔格式錯誤或網域不符:$BACKUP"
import base64, re, sys
from pathlib import Path

def require(ok):
    if not ok:
        raise ValueError

def entry(block):
    attrs = {}
    for line in block.split(b"\n"):
        key, sep, value = line.partition(b":")
        key = key.decode("ascii").lower()
        require(sep and re.fullmatch(r"[\w.-]+(;[\w-]+)*", key))
        require(key not in ("changetype", "control", "version"))
        if value.startswith(b":"):
            value = base64.b64decode(value[1:].lstrip(b" "), validate=True)
        else:
            value = value.lstrip(b" ")
            require(not value.startswith((b"<", b":")))
        attrs.setdefault(key, []).append(value)
    require(next(iter(attrs)) == "dn")
    return attrs

def one(attrs, key):
    value, = attrs[key]
    return value.decode()

try:
    src, people, groups, dest = sys.argv[1:]
    data = Path(src).read_bytes().replace(b"\r\n", b"\n").rstrip(b"\n")
    require(b"\r" not in data and b"\0" not in data)
    account, *rest = data.split(b"\n\n")
    a = entry(account)
    user = one(a, "uid")
    number = one(a, "uidnumber")
    sid = one(a, "sambasid") if "sambasid" in a else ""
    require(re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9._-]*", user))
    require(re.fullmatch(r"[0-9]+", number))
    require("sambasid" not in a or re.fullmatch(r"S-[0-9]+(-[0-9]+)+", sid))
    require(one(a, "dn").lower() == f"uid={user},{people}".lower())
    require(b"posixaccount" in [v.lower() for v in a["objectclass"]])
    primary = one(a, "gidnumber") if "gidnumber" in a else ""
    require("gidnumber" not in a or re.fullmatch(r"[0-9]+", primary))
    print(user, number, sid, primary, sep="\n")
    for block in rest:
        g = entry(block)
        cn = one(g, "cn")
        gid = one(g, "gidnumber")
        dn = re.sub(rb"\\([0-9a-fA-F]{2}|.)", lambda m: bytes.fromhex(m[1].decode()) if len(m[1]) == 2 else m[1], g["dn"][0]).decode()
        require(cn.isprintable() and re.fullmatch(r"[0-9]+", gid))
        require(dn.lower() == f"cn={cn},{groups}".lower())
        require(b"posixgroup" in [v.lower() for v in g["objectclass"]])
        require(user.encode() in g["memberuid"])
        print(gid, cn)
    Path(dest).write_bytes(account + b"\n")
except (ValueError, KeyError, OSError):
    sys.exit(1)
PY
    mapfile -t RESTORE < "$WORK/info"
    USERS=("${RESTORE[0]}")
}

same_group() {
    local o
    o="$(q -b "$GROUPS_OU" "(&(objectClass=posixGroup)(gidNumber=$1))" dn cn memberUid)" || exit 1
    G_DN="$(vals dn <<< "$o")"
    G_MEMBERS="$(vals memberUid <<< "$o")"
    [ "$(vals cn <<< "$o")" = "$2" ]
}

restore_free() {
    local o
    o="$(q -b "$PEOPLE" "(uid=$1)" dn)" || exit 1
    [ -z "$o" ] || die "帳號 $1 已經存在"
    o="$(q -b "$PEOPLE" "(uidNumber=$2)" dn)" || exit 1
    [ -z "$o" ] || die "uidNumber $2 已經存在"
    [ -n "$3" ] || return 0
    o="$(q -b "$BASE" "(sambaSID=$3)" dn)" || exit 1
    [ -z "$o" ] || die "sambaSID $3 已經存在"
}

restore_members() {
    local o dn
    o="$(q -b "$GROUPS_OU" "(&(objectClass=posixGroup)(memberUid=$1))" dn)" || exit 1
    while IFS= read -r dn; do
        [ -z "$dn" ] || in_list "$2" "$dn" || die "備份以外的群組仍列有 $1,沒有修改;先移出再還原:$dn"
    done < <(vals dn <<< "$o")
}

do_restore() {
    local u="${RESTORE[0]}" uidn="${RESTORE[1]}" sid="${RESTORE[2]}" gid="${RESTORE[3]}" o g primary="" pname=""
    local -a groups=() todo=()
    local okdn=""
    restore_free "$u" "$uidn" "$sid"
    for g in "${RESTORE[@]:4}"; do
        [ "${g%% *}" != "$gid" ] || primary="${g#* }"
        if ! same_group "${g%% *}" "${g#* }"; then warn "群組 ${g#* }(gid ${g%% *})已不存在或已換成別的群組，跳過"; continue; fi
        groups+=("$g")
        okdn+="$G_DN"$'\n'
        if in_list "$G_MEMBERS" "$u"; then log "$u 已經在 ${g#* },跳過"; continue; fi
        todo+=("$g")
    done
    if [ -n "$gid" ]; then
        if [ -n "$primary" ]; then
            same_group "$gid" "$primary" || die "主要群組 $primary(gid $gid)已不存在或已換成別的群組，沒有修改"
            pname="$primary"
        else
            o="$(q -b "$GROUPS_OU" "(&(objectClass=posixGroup)(gidNumber=$gid))" cn)"
            pname="$(vals cn <<< "$o")"
            [ -n "$pname" ] || die "找不到主要群組(gid $gid),沒有修改"
        fi
    fi
    restore_members "$u" "$okdn"
    local names; names="無、"; [ ${#groups[@]} -eq 0 ] || names="$(printf '%s、' "${groups[@]#* }")"
    confirm "將還原 $u(uid $uidn),主要群組:${pname:-無}(gid ${gid:-無}),群組:${names%、}"
    [ -z "$gid" ] || same_group "$gid" "$pname" || die "主要群組 $pname(gid $gid)在確認期間有變動，沒有修改"
    restore_free "$u" "$uidn" "$sid"
    okdn=""
    for g in "${groups[@]}"; do
        if same_group "${g%% *}" "${g#* }"; then okdn+="$G_DN"$'\n'; fi
    done
    restore_members "$u" "$okdn"
    ld ldapadd < "$WORK/account" >/dev/null || die "還原帳號 $u 失敗，沒有修改群組。若之後查得到這個帳號，請先核對 uid 是不是 $uidn,再決定要不要補群組"
    local QUERY_STATUS="帳號 $u 可能已還原，群組尚未加入" bad=""
    lookup_user "$u"
    [ -n "$U_DN" ] && [ "$U_UID" = "$u" ] && [ "$U_NUM" = "$uidn" ] || die "無法確認帳號 $u 已還原，沒有修改群組"
    QUERY_STATUS="帳號 $u 已還原，請確認群組"
    for g in "${todo[@]}"; do
        if same_group "${g%% *}" "${g#* }"; then ( member_change add "$G_DN" "${g#* }" "$u" ) || true; fi
    done
    for g in "${groups[@]}"; do
        if ! same_group "${g%% *}" "${g#* }"; then warn "群組 ${g#* }(gid ${g%% *})已不存在或已換成別的群組，沒有加入"; continue; fi
        if in_list "$G_MEMBERS" "$u"; then continue; fi
        g="${g#* }"
        if valid_group "$g"; then bad+=$'\n'"  group-add --group \"$g\" --user $u"
        else bad+=$'\n'"  $g:到 NAS 網頁把 $u 加進群組"; fi
    done
    [ -z "$bad" ] || die "帳號 $u 已還原，但以下群組沒有加入，請逐一補加:$bad"
    log "完成：已還原 $u(uid $uidn)。備份檔仍在 $BACKUP,含密碼雜湊，請妥善保管"
}

do_passwd() {
    local u="${USERS[0]}"
    lookup_user "$u"
    [ -n "$U_DN" ] || die "LDAP 沒有帳號 ${u}"
    prepare_user_pw "$U_UID"
    confirm "將重設 ${U_UID} 的密碼"
    ld ldappasswd -T "$WORK/upw" "$U_DN" >/dev/null || die "設定登入密碼失敗，密碼沒有改"
    pw_ldif "$U_DN" | modify || die "登入密碼已更新，但 SMB 雜湊沒有更新;用同一個密碼重跑 passwd"
    log "完成:${U_UID} 的密碼已更新"
}

do_list() {
    if [ -n "$GROUP" ]; then
        lookup_group "$GROUP"
        local -a m=(); [ -z "$G_MEMBERS" ] || mapfile -t m <<< "$G_MEMBERS"
        log "群組 ${GROUP} 的成員(${#m[@]} 人)"
        [ ${#m[@]} -eq 0 ] || printf '  %s\n' "${m[@]}"
        return 0
    fi
    local us gs
    us="$(q -b "$PEOPLE" "(objectClass=posixAccount)" uid)"
    gs="$(q -b "$GROUPS_OU" "(objectClass=posixGroup)" cn memberUid)"
    python3 -I -c '
import base64, sys
def parse(t):
    out = []; e = None
    for l in t.splitlines():
        if not l.strip():
            e = None; continue
        k, _, v = l.partition(":")
        if v.startswith(":"):
            v = base64.b64decode(v[1:].strip()).decode()
        else:
            v = v.strip()
        if k == "dn":
            e = {}; out.append(e)
        if e is not None:
            e.setdefault(k, []).append(v)
    return out
users = sorted(x for e in parse(sys.argv[1]) for x in e.get("uid", []))
groups = parse(sys.argv[2]); ev = sys.argv[3].lower()
for u in users:
    gs = sorted(g["cn"][0] for g in groups if u in g.get("memberUid", []) and g["cn"][0].lower() != ev)
    print(u.ljust(20) + " " + ",".join(gs))
' "$us" "$gs" "$EVERYONE"
}

main() {
    WORK="$(mktemp -d)"; chmod 700 "$WORK"
    parse "$@"
    prepare_admin_pw
    check_bind
    case "$ACTION" in
        add) do_add ;;
        del) do_del ;;
        restore) do_restore ;;
        passwd) do_passwd ;;
        group-create) do_group_create ;;
        group-add) do_group add ;;
        group-del) do_group delete ;;
        list) do_list ;;
    esac
}

main "$@"
