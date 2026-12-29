#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
用法:
  bash ldap-group-member.sh [選項] add    --group 群組 --user 帳號[,帳號...]
  bash ldap-group-member.sh [選項] remove --group 群組 --user 帳號[,帳號...]
  bash ldap-group-member.sh [選項] list   --group 群組

把 LDAP 帳號加進群組、移出群組，或列出群組成員。在自己的電腦上執行，透過
ldapmodify 直接改 NAS 的 LDAP,不用開 NAS 網頁。

  add     加進群組;已經在群組的人跳過
  remove  移出群組;不在群組的人跳過
  list    列出群組目前的成員(不修改)

選項:
  --nas HOST            NAS 的 IP 或名稱(必填)
  --domain DOMAIN       LDAP 網域，例如 example.com(必填)
  --group NAME          群組名稱
  --user A[,B...]       帳號，可重複或用逗號
  --admin-dn DN         LDAP 管理員 DN,預設 cn=admin,<網域的 dc>
  --admin-pw-file FILE  管理員密碼檔(權限 600);沒給就執行時輸入
  --port PORT           LDAPS 埠，預設 636
  --tls-reqcert MODE    never|allow|try|demand,預設 allow
  --yes                 不問確認
  -h, --help            顯示這份說明

執行前會先確認群組和帳號都存在、列出要改的內容，輸入 y 才修改。
改完後節點上要等 sssd 快取過期，或在節點上執行 sudo sss_cache -E 立即生效。
需要 ldap-utils(ldapsearch、ldapmodify)。
EOF
}

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }

ACTION=""; NAS=""; DOMAIN=""; GROUP=""; USERS=(); ADMIN_DN=""; PW_FILE=""
PORT=636; TLS=allow; YES=0; WORK=""

cleanup() { [ -z "$WORK" ] || rm -rf "$WORK"; }
trap cleanup EXIT

valid_name() { [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]; }

parse() {
    while [ $# -gt 0 ]; do
        case "$1" in
            add|remove|list) [ -z "$ACTION" ] || die "只能指定一個動作"; ACTION="$1"; shift ;;
            --nas)           NAS="${2:?--nas 要給值}"; shift 2 ;;
            --domain)        DOMAIN="${2:?--domain 要給值}"; shift 2 ;;
            --group)         GROUP="${2:?--group 要給值}"; shift 2 ;;
            --user)          IFS=, read -ra _u <<< "${2:?--user 要給值}"; USERS+=("${_u[@]}"); shift 2 ;;
            --admin-dn)      ADMIN_DN="${2:?--admin-dn 要給值}"; shift 2 ;;
            --admin-pw-file) PW_FILE="${2:?--admin-pw-file 要給值}"; shift 2 ;;
            --port)          PORT="${2:?--port 要給值}"; shift 2 ;;
            --tls-reqcert)   TLS="${2:?--tls-reqcert 要給值}"; shift 2 ;;
            --yes|-y)        YES=1; shift ;;
            -h|--help)       usage; exit 0 ;;
            *)               die "不認得的參數:$1(看 --help)" ;;
        esac
    done
    [ -n "$ACTION" ] || { usage >&2; exit 1; }
    [ -n "$NAS" ] || die "要給 --nas"
    [ -n "$DOMAIN" ] || die "要給 --domain"
    [ -n "$GROUP" ] || die "要給 --group"
    valid_name "$GROUP" || die "群組名稱只能有英數字和 . _ -:$GROUP"
    [[ "$PORT" =~ ^[0-9]+$ ]] || die "--port 要是數字"
    case "$TLS" in never|allow|try|demand) ;; *) die "--tls-reqcert 只能是 never|allow|try|demand" ;; esac
    if [ "$ACTION" != list ]; then
        [ ${#USERS[@]} -gt 0 ] || die "要給 --user"
        local u; for u in "${USERS[@]}"; do valid_name "$u" || die "帳號名稱只能有英數字和 . _ -:$u"; done
    fi
    [[ "$DOMAIN" == *.* ]] || DOMAIN="${DOMAIN}.com"
    BASE="dc=${DOMAIN//./,dc=}"
    [ -n "$ADMIN_DN" ] || ADMIN_DN="cn=admin,${BASE}"
}

prepare_pw() {
    WORK="$(mktemp -d)"; chmod 700 "$WORK"
    if [ -n "$PW_FILE" ]; then
        [ -r "$PW_FILE" ] || die "讀不到密碼檔:$PW_FILE"
        case "$(stat -c %a "$PW_FILE")" in 600|400) ;; *) die "密碼檔權限要是 600(chmod 600 $PW_FILE)" ;; esac
        ( umask 077; head -n1 "$PW_FILE" | tr -d '\r\n' > "$WORK/pw" )
    else
        local p
        [ -t 1 ] && printf '\e[?1004l'
        read -rsp "LDAP 管理員($ADMIN_DN)密碼:" p || true; echo
        p="${p//$'\e[I'/}"; p="${p//$'\e[O'/}"
        [ -n "$p" ] || die "沒有輸入密碼"
        ( umask 077; printf '%s' "$p" > "$WORK/pw" )
        unset p
    fi
}

ld() { LDAPTLS_REQCERT="$TLS" "$@" -x -H "ldaps://${NAS}:${PORT}" -D "$ADMIN_DN" -y "$WORK/pw"; }

search() { ld ldapsearch -LLL -o ldif-wrap=no -b "$BASE" "$@"; }

group_members() {
    local out
    out="$(search "(&(objectClass=posixGroup)(cn=${GROUP}))" dn memberUid)" || die "查詢 LDAP 失敗(密碼錯誤或連不到 ${NAS}:${PORT})"
    grep -q '^dn: ' <<< "$out" || die "LDAP 沒有群組 ${GROUP}"
    GROUP_DN="$(sed -n 's/^dn: //p' <<< "$out" | head -n1)"
    mapfile -t MEMBERS < <(sed -n 's/^memberUid: //p' <<< "$out")
}

user_exists() {
    local out
    out="$(search "(&(objectClass=posixAccount)(uid=$1))" dn)" || die "查詢 LDAP 失敗"
    grep -q '^dn: ' <<< "$out"
}

is_member() { local m; for m in "${MEMBERS[@]}"; do [ "$m" = "$1" ] && return 0; done; return 1; }

main() {
    parse "$@"
    prepare_pw
    group_members
    if [ "$ACTION" = list ]; then
        log "群組 ${GROUP} 的成員(${#MEMBERS[@]} 人)"
        [ ${#MEMBERS[@]} -eq 0 ] || printf '  %s\n' "${MEMBERS[@]}"
        return 0
    fi
    local u todo=()
    for u in "${USERS[@]}"; do
        if [ "$ACTION" = add ]; then
            user_exists "$u" || die "LDAP 沒有帳號 ${u}"
            if is_member "$u"; then log "${u} 已經在 ${GROUP},跳過"; else todo+=("$u"); fi
        else
            if is_member "$u"; then todo+=("$u"); else log "${u} 不在 ${GROUP},跳過"; fi
        fi
    done
    if [ ${#todo[@]} -eq 0 ]; then log "沒有要改的"; return 0; fi
    local verb; [ "$ACTION" = add ] && verb="加進" || verb="移出"
    echo "將把 ${todo[*]} ${verb}群組 ${GROUP}(${GROUP_DN})"
    if [ "$YES" -ne 1 ]; then
        local a; read -rp "確定修改？輸入 y 繼續:" a || true
        [ "$a" = y ] || die "已取消，沒有修改"
    fi
    local op; [ "$ACTION" = add ] && op=add || op=delete
    { echo "dn: ${GROUP_DN}"; echo "changetype: modify"; echo "${op}: memberUid"
      for u in "${todo[@]}"; do echo "memberUid: ${u}"; done; } | ld ldapmodify >/dev/null \
        || die "ldapmodify 失敗，群組沒有修改"
    group_members
    for u in "${todo[@]}"; do
        if [ "$ACTION" = add ]; then is_member "$u" || die "${u} 沒有出現在 ${GROUP}"
        else ! is_member "$u" || die "${u} 仍在 ${GROUP}"; fi
    done
    log "完成:${todo[*]} 已${verb} ${GROUP}。節點上執行 sudo sss_cache -E 可立即生效"
}

main "$@"
