#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
用法:bash ldap-user.sh [共用選項] <子命令> [參數]

管理 NAS 上的 LDAP 帳號與群組成員。在自己的電腦上執行(要有 ldap-utils、python3),
用 LDAP 管理員帳號直接改 NAS 的 LDAP。新增帳號請用這支，不要用 QTS 網頁的「建立使用者」
(實測會讓 NAS 的 LDAP 伺服器被停用)。

子命令
  add       --user 帳號 [--group 群組,...] [--password-file 檔案]
            新增帳號(屬性和 QTS 建立的一樣，含 SMB 用的密碼雜湊),加入所有帳號的主要群組
            與 --group 指定的群組，再建立 NAS 家目錄。帳號已經存在時只補群組。
  del       --user 帳號 [--backup-dir 資料夾]
            刪除帳號：先把帳號與它所在的群組匯出成 ldif 備份，再移出所有群組、刪除帳號。
            不存在就跳過。NAS 家目錄與節點上的資料不動。
  passwd    --user 帳號 [--password-file 檔案]
            重設密碼(節點登入、NAS、SMB、Wi-Fi 用同一組)。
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
  --bind-user NAME      建家目錄時查詢用的 LDAP 帳號，預設 ldap-reader
  --bind-pw-file FILE   查詢帳號的密碼檔(600);沒給就由家目錄步驟詢問
  --no-home             add 之後不建立 NAS 家目錄
  --port PORT           LDAPS 埠，預設 636
  --tls-reqcert MODE    never|allow|try|demand,預設 allow
  --dry-run             只顯示會做什麼，不修改
  --yes                 不問確認
  -h, --help            顯示這份說明

改完群組後，節點上要等 sssd 快取過期，或在節點上執行 sudo sss_cache -E 立即生效。
EOF
}

die()  { echo "錯誤:$*" >&2; exit 1; }
warn() { echo "警告:$*" >&2; }
log()  { echo "==> $*"; }

SELF_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ACTION=""; NAS=""; DOMAIN=""; GROUP=""; USERS=(); GROUPS_ARG=(); ADMIN_DN=""; PW_FILE=""; UPW_FILE=""
EVERYONE="Domain Users"; BACKUP_DIR="${HOME}/.local/share/nas_setup/ldap-backup"
HOME_SSH=""; BIND_USER="ldap-reader"; BIND_PW_FILE=""; NO_HOME=0
PORT=636; TLS=allow; DRY=0; YES=0; WORK=""

cleanup() { [ -z "$WORK" ] || rm -rf "$WORK"; }
trap cleanup EXIT

valid_user()  { [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]]; }
valid_group() { [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9._\ -]*$ ]]; }
split_add() { local -n _arr="$1"; local _x; IFS=, read -ra _x <<< "$2"; _arr+=("${_x[@]}"); }

parse() {
    while [ $# -gt 0 ]; do
        case "$1" in
            add|del|passwd|group-add|group-del|list)
                [ -z "$ACTION" ] || die "只能指定一個子命令"; ACTION="$1"; shift ;;
            --nas)            NAS="${2:?--nas 要給值}"; shift 2 ;;
            --domain)         DOMAIN="${2:?--domain 要給值}"; shift 2 ;;
            --user)           split_add USERS "${2:?--user 要給值}"; shift 2 ;;
            --group)          split_add GROUPS_ARG "${2:?--group 要給值}"; shift 2 ;;
            --admin-dn)       ADMIN_DN="${2:?--admin-dn 要給值}"; shift 2 ;;
            --admin-pw-file)  PW_FILE="${2:?--admin-pw-file 要給值}"; shift 2 ;;
            --password-file)  UPW_FILE="${2:?--password-file 要給值}"; shift 2 ;;
            --everyone-group) EVERYONE="${2:?--everyone-group 要給值}"; shift 2 ;;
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
    case "$TLS" in never|allow|try|demand) ;; *) die "--tls-reqcert 只能是 never|allow|try|demand" ;; esac
    local u g
    for u in "${USERS[@]}"; do valid_user "$u" || die "帳號名稱只能有英數字和 . _ -:$u"; done
    for g in "${GROUPS_ARG[@]}"; do valid_group "$g" || die "群組名稱不合法:$g"; done
    case "$ACTION" in
        add|del|passwd) [ ${#USERS[@]} -eq 1 ] || die "${ACTION} 要給一個 --user" ;;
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
}

check_file() {
    [ -r "$1" ] || die "讀不到密碼檔:$1"
    case "$(stat -c %a "$1")" in 600|400) ;; *) die "密碼檔權限要是 600(chmod 600 $1)" ;; esac
}

read_secret() {
    local _v
    read -rsp "$2" _v || true; echo >&2
    _v="${_v//$'\e[I'/}"; _v="${_v//$'\e[O'/}"
    printf -v "$1" '%s' "$_v"
}

prepare_admin_pw() {
    WORK="$(mktemp -d)"; chmod 700 "$WORK"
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
    mapfile -t HASH < <(python3 -I "$SELF_DIR/ldap-hash.py" < "$WORK/upw") || die "算不出密碼雜湊"
    [ ${#HASH[@]} -eq 2 ] || die "算不出密碼雜湊"
}

ld() { local c="$1"; shift; LDAPTLS_REQCERT="$TLS" "$c" -x -H "ldaps://${NAS}:${PORT}" -D "$ADMIN_DN" -y "$WORK/apw" "$@"; }
search() { ld ldapsearch -LLL -o ldif-wrap=no "$@"; }
modify() { [ "$DRY" -eq 1 ] && return 0; ld ldapmodify >/dev/null; }
attr_of() { sed -n "s/^$1: //p"; }

confirm() {
    echo "$1"
    if [ "$DRY" -eq 1 ]; then log "--dry-run:不修改"; exit 0; fi
    [ "$YES" -eq 1 ] && return 0
    local a; read -rp "確定修改？輸入 y 繼續:" a || true
    [ "$a" = y ] || die "已取消，沒有修改"
}

check_bind() { search -b "$BASE" -s base "(objectClass=*)" dn >/dev/null 2>&1 || die "LDAP 登入失敗(管理員密碼錯誤或連不到 ${NAS}:${PORT})"; }

user_dn() { search -b "$PEOPLE" "(&(objectClass=posixAccount)(uid=$1))" dn | sed -n 's/^dn: //p' | head -n1; }
group_entry() { search -b "$GROUPS_OU" "(&(objectClass=posixGroup)(cn=$1))" dn memberUid; }
group_dn_of() { group_entry "$1" | sed -n 's/^dn: //p' | head -n1; }
group_has() { group_entry "$1" | attr_of memberUid | grep -qxF "$2"; }
need_group() { [ -n "$(group_dn_of "$1")" ] || die "LDAP 沒有群組 $1"; }
user_groups() { search -b "$GROUPS_OU" "(&(objectClass=posixGroup)(memberUid=$1))" cn | attr_of cn; }

member_change() {
    local op="$1" g="$2"; shift 2
    local dn; dn="$(group_dn_of "$g")"
    { echo "dn: ${dn}"; echo "changetype: modify"; echo "${op}: memberUid"
      local u; for u in "$@"; do echo "memberUid: ${u}"; done; } | modify || die "修改群組 ${g} 失敗"
}

do_group() {
    local op="$1" g="$GROUP" u todo=()
    need_group "$g"
    if [ "$op" = delete ] && [ "${g,,}" = "${EVERYONE,,}" ]; then
        die "${g} 是所有帳號都在的主要群組，不能移出;要停用帳號請用 del"
    fi
    for u in "${USERS[@]}"; do
        if [ "$op" = add ]; then
            [ -n "$(user_dn "$u")" ] || die "LDAP 沒有帳號 ${u}"
            if group_has "$g" "$u"; then log "${u} 已經在 ${g},跳過"; else todo+=("$u"); fi
        else
            if group_has "$g" "$u"; then todo+=("$u"); else log "${u} 不在 ${g},跳過"; fi
        fi
    done
    [ ${#todo[@]} -gt 0 ] || { log "沒有要改的"; return 0; }
    local verb; [ "$op" = add ] && verb="加進" || verb="移出"
    confirm "將把 ${todo[*]} ${verb}群組 ${g}"
    member_change "$op" "$g" "${todo[@]}"
    for u in "${todo[@]}"; do
        if [ "$op" = add ]; then group_has "$g" "$u" || die "${u} 沒有出現在 ${g}"
        else ! group_has "$g" "$u" || die "${u} 仍在 ${g}"; fi
    done
    log "完成:${todo[*]} 已${verb} ${g}。節點上執行 sudo sss_cache -E 可立即生效"
}

ensure_groups() {
    local u="$1" g; shift
    for g in "$@"; do
        if group_has "$g" "$u"; then log "${u} 已經在 ${g}"
        else member_change add "$g" "$u"; log "${u} 加進 ${g}"; fi
    done
}

next_free() {
    local n="$1"; shift
    local -A used=(); local x
    for x in "$@"; do used[$x]=1; done
    while [ -n "${used[$n]:-}" ]; do n=$((n + 1)); done
    echo "$n"
}

cas() {
    local dn="$1" a="$2" old="$3" new="$4"
    printf 'dn: %s\nchangetype: modify\ndelete: %s\n%s: %s\n-\nadd: %s\n%s: %s\n' "$dn" "$a" "$a" "$old" "$a" "$a" "$new" \
        | modify || die "${dn} 的 ${a} 被別人改過(可能同時有人在 QTS 建帳號),沒有建立帳號，請重跑"
}

pw_ldif() {
    local dn="$1" has_lm="$2" now days
    now="$(date +%s)"; days=$((now / 86400))
    echo "dn: ${dn}"; echo "changetype: modify"
    echo "replace: sambaNTPassword"; echo "sambaNTPassword: ${HASH[0]}"; echo "-"
    if [ "${HASH[1]}" != "-" ]; then echo "replace: sambaLMPassword"; echo "sambaLMPassword: ${HASH[1]}"; echo "-"
    elif [ "$has_lm" = 1 ]; then echo "delete: sambaLMPassword"; echo "-"; fi
    echo "replace: sambaPwdLastSet"; echo "sambaPwdLastSet: ${now}"; echo "-"
    echo "replace: shadowLastChange"; echo "shadowLastChange: ${days}"
}

set_password() {
    local dn="$1" has_lm=0
    search -b "$dn" -s base "(objectClass=*)" sambaLMPassword | grep -q '^sambaLMPassword:' && has_lm=1
    [ "$DRY" -eq 1 ] && return 0
    ld ldappasswd -T "$WORK/upw" "$dn" >/dev/null || die "設定登入密碼失敗"
    pw_ldif "$dn" "$has_lm" | modify || die "設定 SMB 密碼失敗"
}

run_home() {
    local u="$1"
    [ "$NO_HOME" -eq 0 ] || { log "略過 NAS 家目錄(--no-home)"; return 0; }
    local h="$SELF_DIR/init-nas-home.sh"
    if [ ! -f "$h" ]; then
        warn "找不到 init-nas-home.sh,NAS 家目錄沒有建立;之後手動建立"
        return 0
    fi
    local args=(--nas "$HOME_SSH" --user "$u" --bind-user "$BIND_USER")
    [ -z "$BIND_PW_FILE" ] || args+=(--bind-pw-file "$BIND_PW_FILE")
    log "建立 NAS 家目錄:bash init-nas-home.sh ${args[*]}"
    bash "$h" "${args[@]}" || warn "NAS 家目錄沒有建立成功，帳號已建立;修好後重跑:bash ${h} ${args[*]}"
}

do_add() {
    local u="${USERS[0]}" g
    need_group "$EVERYONE"
    for g in "${GROUPS_ARG[@]}"; do need_group "$g"; done
    local dn; dn="$(user_dn "$u")"
    if [ -n "$dn" ]; then
        log "${u} 已經存在，不重建，只確認群組"
        [ ${#GROUPS_ARG[@]} -eq 0 ] || confirm "將確認 ${u} 在群組:${GROUPS_ARG[*]}"
        ensure_groups "$u" "$EVERYONE" "${GROUPS_ARG[@]}"
        return 0
    fi
    local egid; egid="$(search -b "$GROUPS_OU" "(&(objectClass=posixGroup)(cn=${EVERYONE}))" gidNumber | attr_of gidNumber | head -n1)"
    [[ "$egid" =~ ^[0-9]+$ ]] || die "讀不到 ${EVERYONE} 的 gidNumber"
    prepare_user_pw "$u"
    local cur_dn="cn=curid,ou=idpoolconf,${BASE}" cur
    cur="$(search -b "$cur_dn" -s base "(objectClass=*)" uidNumber | attr_of uidNumber)"
    [[ "$cur" =~ ^[0-9]+$ ]] || die "讀不到 ${cur_dn} 的 uidNumber"
    local -a uids; mapfile -t uids < <(search -b "$PEOPLE" "(objectClass=posixAccount)" uidNumber | attr_of uidNumber)
    local uidn; uidn="$(next_free "$cur" "${uids[@]}")"
    local dom; dom="$(search -b "$BASE" "(objectClass=sambaDomain)" sambaSID sambaNextUserRid)"
    local dom_dn sid rid0
    dom_dn="$(sed -n 's/^dn: //p' <<< "$dom" | head -n1)"
    sid="$(attr_of sambaSID <<< "$dom" | head -n1)"
    rid0="$(attr_of sambaNextUserRid <<< "$dom" | head -n1)"
    if [ -z "$dom_dn" ] || [ -z "$sid" ] || ! [[ "$rid0" =~ ^[0-9]+$ ]]; then die "讀不到 sambaDomain 的 SID 與 sambaNextUserRid"; fi
    local -a rids; mapfile -t rids < <(search -b "$BASE" "(sambaSID=${sid}-*)" sambaSID | attr_of sambaSID | sed -n "s/^${sid}-//p")
    local rid; rid="$(next_free "$rid0" "${rids[@]}")"
    dn="uid=${u},${PEOPLE}"
    confirm "將建立 ${u}(uid ${uidn}、SID ${sid}-${rid}),群組:${EVERYONE}${GROUPS_ARG[*]:+ ${GROUPS_ARG[*]}}"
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
    } | ld ldapadd >/dev/null || die "建立帳號失敗(uid/RID 計數已往後推，不影響其他帳號)"
    ld ldappasswd -T "$WORK/upw" "$dn" >/dev/null || die "帳號已建立但登入密碼沒設好，請執行 passwd 重設"
    ensure_groups "$u" "$EVERYONE" "${GROUPS_ARG[@]}"
    log "完成：已建立 ${u}"
    run_home "$u"
}

do_del() {
    local u="${USERS[0]}" dn
    dn="$(user_dn "$u")"
    [ -n "$dn" ] || { log "${u} 不存在，跳過"; return 0; }
    local uidn; uidn="$(search -b "$dn" -s base "(objectClass=*)" uidNumber | attr_of uidNumber)"
    local -a gs; mapfile -t gs < <(user_groups "$u")
    confirm "將刪除 ${u}(${dn}),並移出群組:${gs[*]:-無}"
    ( umask 077; mkdir -p "$BACKUP_DIR" ) 2>/dev/null || die "無法建立備份資料夾 ${BACKUP_DIR},沒有刪除"
    local f; f="${BACKUP_DIR}/${u}-$(date +%Y%m%d-%H%M%S).ldif"
    ( umask 077
      { search -b "$dn" -s base "(objectClass=*)" '*'
        search -b "$GROUPS_OU" "(&(objectClass=posixGroup)(memberUid=${u}))" cn memberUid; } > "$f" ) 2>/dev/null \
        || die "無法寫入備份 ${f},沒有刪除"
    grep -q "^dn: ${dn}\$" "$f" || die "備份內容不完整，沒有刪除"
    log "備份:${f}"
    local g; for g in "${gs[@]}"; do member_change delete "$g" "$u"; done
    ld ldapdelete "$dn" || die "刪除帳號失敗(已移出群組，備份在 ${f})"
    log "完成：已刪除 ${u}(uid ${uidn})。NAS 家目錄沒有動"
    log "節點上的家目錄、linger 等請用 cleanup-ldap-user.sh 清除;rootless docker 的 /etc/subuid、/etc/subgid 那一行與 /var/lib/rootless-docker/${uidn} 目前要手動刪除"
}

do_passwd() {
    local u="${USERS[0]}" dn
    dn="$(user_dn "$u")"
    [ -n "$dn" ] || die "LDAP 沒有帳號 ${u}"
    prepare_user_pw "$u"
    confirm "將重設 ${u} 的密碼"
    set_password "$dn"
    log "完成:${u} 的密碼已更新"
}

do_list() {
    if [ -n "$GROUP" ]; then
        need_group "$GROUP"
        local -a m; mapfile -t m < <(group_entry "$GROUP" | attr_of memberUid)
        log "群組 ${GROUP} 的成員(${#m[@]} 人)"
        [ ${#m[@]} -eq 0 ] || printf '  %s\n' "${m[@]}"
        return 0
    fi
    local -a us; mapfile -t us < <(search -b "$PEOPLE" "(objectClass=posixAccount)" uid | attr_of uid | sort)
    local u
    for u in "${us[@]}"; do
        printf '%-20s %s\n' "$u" "$(user_groups "$u" | grep -vixF "$EVERYONE" | sort | paste -sd, -)"
    done
}

main() {
    parse "$@"
    prepare_admin_pw
    check_bind
    case "$ACTION" in
        add) do_add ;;
        del) do_del ;;
        passwd) do_passwd ;;
        group-add) do_group add ;;
        group-del) do_group delete ;;
        list) do_list ;;
    esac
}

main "$@"
