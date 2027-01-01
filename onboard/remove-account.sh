#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
上線完成後刪掉安裝系統時建立的本機帳號(連同家目錄),之後只用 LDAP 帳號和管理帳號。
刪之前先確認:管理帳號只用 key 從實驗室網段登入的設定正確、LDAP 帳號用 getent 查得到;
任何一項沒過就停下,不刪。刪之前先結束這個帳號的所有程序。刪完後更新主機稽核規則。

用法(在目標機器上,用 root 執行):
  sudo bash remove-account.sh here --user NAME --admin ADMIN --subnet CIDR --ldap-user LDAP_USER

  --user NAME        要刪的本機帳號(安裝系統時建立的)
  --admin ADMIN      管理帳號(不會刪)
  --subnet CIDR      管理帳號允許 SSH 連入的網段(交給 admin-account.sh check)
  --ldap-user NAME   用來確認 LDAP 查得到的帳號(onboard.conf 的 LDAP_CHECK_USER)
  -h, --help         顯示這份說明

帳號已經不在時只更新主機稽核規則,成功時結束碼 0。不刪 root、管理帳號、UID 小於 1000 的系統帳號,不在 /etc/passwd 的帳號(LDAP 帳號)不刪,結束碼 0。
TXT
    exit "${1:-1}"
}

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
USER_NAME=""; ADMIN=""; SUBNET=""; LDAP_USER=""

[ "${1:-}" = here ] || usage 1
shift
while [ $# -gt 0 ]; do
    case "$1" in
        --user)      USER_NAME="${2:?}"; shift 2 ;;
        --admin)     ADMIN="${2:?}"; shift 2 ;;
        --subnet)    SUBNET="${2:?}"; shift 2 ;;
        --ldap-user) LDAP_USER="${2:?}"; shift 2 ;;
        -h|--help)   usage 0 ;;
        *)           die "不認得的參數:$1(請看 --help)" ;;
    esac
done
[[ "$USER_NAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "--user 不合規則:${USER_NAME:-<空白>}"
[[ "$ADMIN" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "--admin 不合規則:${ADMIN:-<空白>}"
[ -n "$SUBNET" ] || die "要給 --subnet"
[ "$USER_NAME" != root ] && [ "$USER_NAME" != "$ADMIN" ] || die "不能刪 $USER_NAME"

line="$(awk -F: -v u="$USER_NAME" '$1==u' /etc/passwd)"
if [ -z "$line" ]; then
    if getent passwd "$USER_NAME" >/dev/null 2>&1; then log "$USER_NAME 不是本機帳號(不在 /etc/passwd,例如已合併成 LDAP 帳號),不用刪"; exit 0; fi
    log "已經沒有本機帳號 $USER_NAME,不用刪"
    bash "$DIR/host-audit.sh" refresh
    exit 0
fi
[ "$(cut -d: -f3 <<< "$line")" -ge 1000 ] || die "$USER_NAME 是系統帳號(UID 小於 1000),不刪"

bash "$DIR/admin-account.sh" check --user "$ADMIN" --subnet "$SUBNET" || die "管理帳號 $ADMIN 的檢查沒過,沒有刪 $USER_NAME"
[ -n "$LDAP_USER" ] || die "沒有 LDAP 檢查帳號(onboard.conf 的 LDAP_CHECK_USER),沒有刪 $USER_NAME"
getent passwd "$LDAP_USER" >/dev/null 2>&1 || die "getent 查不到 LDAP 帳號 $LDAP_USER,沒有刪 $USER_NAME"
! awk -F: -v u="$LDAP_USER" '$1==u{f=1} END{exit !f}' /etc/passwd || die "$LDAP_USER 是本機帳號,不能用來確認 LDAP,沒有刪 $USER_NAME"
log "管理帳號 $ADMIN 檢查通過,LDAP 帳號 $LDAP_USER 查得到"

log "結束 $USER_NAME 的程序"
pkill -KILL -u "$USER_NAME" 2>/dev/null || true
for _ in $(seq 1 10); do pgrep -u "$USER_NAME" >/dev/null 2>&1 || break; sleep 1; done
busy=""; known=1
if units="$(systemctl list-units --plain --no-legend 'onboard-*' 2>/dev/null)"; then
    for u in $(awk '{print $1}' <<< "$units"); do
        e="$(systemctl show -p ExecStart --value "$u" 2>/dev/null)" || { known=0; break; }
        busy="$busy$e"$'\n'
    done
else
    known=0
fi
for d in /tmp/onboard.*; do
    [ "$known" -eq 1 ] || { log "查不到 systemd 的狀態,不刪 /tmp/onboard.*"; break; }
    [ -d "$d" ] && [ "$(stat -c %U "$d" 2>/dev/null)" = "$USER_NAME" ] || continue
    if grep -qF "$d/" <<< "$busy"; then log "$d 還有上線在用,不刪"; continue; fi
    rm -rf "$d"
done
log "刪除 $USER_NAME(連同家目錄)"
home="$(cut -d: -f6 <<< "$line")"
out="$(userdel -r "$USER_NAME" 2>&1)" || { printf '%s\n' "$out" >&2; die "userdel -r $USER_NAME 失敗,看上面的訊息"; }
[ -z "$out" ] || grep -v 'mail spool' <<< "$out" >&2 || true
! awk -F: -v u="$USER_NAME" '$1==u{f=1} END{exit !f}' /etc/passwd || die "$USER_NAME 沒有刪掉(userdel 失敗)"
[ -z "$home" ] || [ "$home" = / ] || [ ! -e "$home" ] || die "$USER_NAME 已刪除,但家目錄 $home 還在"
log "已刪除 $USER_NAME"
bash "$DIR/host-audit.sh" refresh || die "$USER_NAME 已刪除,但主機稽核規則沒有更新,看上面的訊息"
