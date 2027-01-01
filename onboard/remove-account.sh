#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
上線完成後刪掉安裝系統時建立的本機帳號(連同家目錄),之後只用 LDAP 帳號和管理帳號。
刪之前先確認:管理帳號只用 key 從實驗室網段登入的設定正確、LDAP 帳號用 getent 查得到;
再檢查 systemd 服務、計時器、socket、path、target 與 drop-in 的 User、Group（名稱或數字 ID）及家目錄路徑，以帳號為實例的範本單元，略過 onboard-* 單元。
也檢查系統 cron 的使用者欄位及個人排程（略過註解和環境設定）。
有依賴就列出檔案並停下，不結束程序也不刪除。全部通過才結束該帳號的程序並刪除。

用法(在目標機器上,用 root 執行):
  sudo bash remove-account.sh here --user NAME --admin ADMIN --subnet CIDR --ldap-user LDAP_USER

  --user NAME        要刪的本機帳號(安裝系統時建立的)
  --admin ADMIN      管理帳號(不會刪)
  --subnet CIDR      管理帳號允許 SSH 連入的網段(交給 admin-account.sh check)
  --ldap-user NAME   用來確認 LDAP 查得到的帳號(onboard.conf 的 LDAP_CHECK_USER)
  -h, --help         顯示這份說明

不刪管理帳號、UID 小於 1000 的系統帳號或 LDAP 帳號。
刪除成功或本機帳號已不存在時，若已安裝稽核規則，會重跑同目錄的 host-audit.sh here。
未啟用轉送時加 --no-forward。更新失敗會以非零結束碼停止，並列出重跑指令。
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

refresh_audit() {
    [ -f /etc/audit/rules.d/50-nas-audit.rules ] || return 0
    local args=(here)
    local plugin=/etc/audit/plugins.d/syslog.conf
    [ -f "$plugin" ] || plugin=/etc/audisp/plugins.d/syslog.conf
    if [ -f "$plugin" ] && grep -Eiq '^[[:space:]]*active[[:space:]]*=[[:space:]]*no[[:space:]]*(#.*)?$' "$plugin"; then
        args+=(--no-forward)
    fi
    bash "$DIR/host-audit.sh" "${args[@]}" ||
        die "本機帳號 $USER_NAME 已刪除，稽核規則更新失敗。排除上面的問題後，從管理端加 --from cleanup 重跑上線，或在主機的 repo 目錄執行 sudo bash onboard/host-audit.sh ${args[*]}"
}

dependencies() {
    local dir file unit template group personal="/var/spool/cron/crontabs/$USER_NAME"
    local files=() templates=()
    group="$(id -gn "$USER_NAME")" || return 1
    for dir in /{etc,usr/lib,lib,run}/systemd/system; do
        for file in "$dir"/*.{service,timer,socket,path,target}{,.d/*.conf} "$dir"/service.d/*.conf; do
            [[ "$file" == "$dir"/onboard-* ]] && continue
            [ -f "$file" ] && files+=("$file")
        done
        for file in "$dir"/{,*.wants/,*.requires/}*@{"$USER_NAME","$uid"}.{service,timer,socket,path}{,.d}; do
            unit="${file##*/}"
            [[ "$unit" == onboard-* ]] && continue
            [ -L "$file" ] || [ -e "$file" ] || continue
            templates=()
            for template in /{etc,usr/lib,lib,run}/systemd/system/"${unit%%@*}"@{,"$USER_NAME","$uid"}{.*,.*.d/*.conf}; do
                [ -f "$template" ] && templates+=("$template")
            done
            if [ ${#templates[@]} -eq 0 ] || grep -q '%[iI]' "${templates[@]}"; then echo "$file"; fi
        done
    done
    for file in /etc/crontab /etc/cron.d/* "$personal"; do
        [ -f "$file" ] && files+=("$file")
    done
    awk -v user="$USER_NAME" -v uid="$uid" -v group="$group" -v gid="$gid" -v home="$home" -v personal="$personal" '
        function uses_home(value, pos, before, after) {
            if (home == "" || home == "/") return 0
            gsub(/\/(\.?\/)+/, "/", value)
            while (sub(/\/[^\/[:space:]]+\/\.\.\//, "/", value)) {}
            while ((pos = index(value, home))) {
                before = substr(value, 1, pos - 1)
                sub(/^.*[[:space:]"\047`=:,;(){}<>|&]/, "", before)
                value = substr(value, pos + length(home))
                after = substr(value, 1, 1)
                if (before ~ /^([-+@!]*|-[[:alnum:]]*)$/ && after !~ /[[:alnum:]_.+@-]/) return 1
            }
            return 0
        }
        function uses_instance(value, n, i, words) {
            n = split(value, words, /[[:space:]]+/)
            for (i = 1; i <= n; i++) {
                if (words[i] !~ /@.*\.(service|timer|socket|path)$/) continue
                sub(/^[^@]*@/, "", words[i])
                sub(/\.[a-z]+$/, "", words[i])
                if (words[i] == user || words[i] == uid) return 1
            }
            return 0
        }
        FNR == 1 { pending = "" }
        /^[[:space:]]*($|[#;])/ || seen[FILENAME] { next }
        FILENAME == personal || FILENAME ~ /^\/etc\/cron/ {
            if (/^[[:space:]]*[[:alpha:]_][[:alnum:]_]*[[:space:]]*=/) next
            if ($1 ~ /^@(reboot|yearly|annually|monthly|weekly|daily|midnight|hourly)$/) field = 2
            else if ($1 ~ /^[0-9*]/) field = 6
            else next
            if (FILENAME == personal ? NF >= field : (NF > field && $field == user)) {
                print FILENAME
                seen[FILENAME] = 1
            }
            next
        }
        {
            $0 = pending $0
            pending = ""
            if (sub(/\\$/, " ")) {
                pending = $0
                next
            }
        }
        /^[[:space:]]*[[:alnum:]]+[[:space:]]*=/ {
            key = $1
            sub(/=.*/, "", key)
            sub(/^[^=]*=[[:space:]]*/, "")
            sub(/[[:space:]]+$/, "")
            if ((key == "User" && ($0 == user || $0 == uid)) ||
                (key == "Group" && ($0 == user || $0 == group || $0 == gid)) ||
                (key ~ /^(Wants|Requires|Requisite|BindsTo|Upholds|Unit|Service|Sockets)$/ && uses_instance($0)) || uses_home($0)) {
                print FILENAME
                seen[FILENAME] = 1
            }
        }
    ' /dev/null "${files[@]}"
}

line="$(awk -F: -v u="$USER_NAME" '$1==u' /etc/passwd)"
if [ -z "$line" ]; then
    if getent passwd "$USER_NAME" >/dev/null 2>&1; then
        log "$USER_NAME 不是本機帳號(不在 /etc/passwd,例如已合併成 LDAP 帳號),不用刪"
    else
        log "已經沒有本機帳號 $USER_NAME,不用刪"
    fi
    refresh_audit
    exit 0
fi
IFS=: read -r _ _ uid gid _ home _ <<< "$line"
[ "$uid" -ge 1000 ] || die "$USER_NAME 是系統帳號(UID 小於 1000),不刪"

bash "$DIR/admin-account.sh" check --user "$ADMIN" --subnet "$SUBNET" || die "管理帳號 $ADMIN 的檢查沒過,沒有刪 $USER_NAME"
[ -n "$LDAP_USER" ] || die "沒有 LDAP 檢查帳號(onboard.conf 的 LDAP_CHECK_USER),沒有刪 $USER_NAME"
getent passwd "$LDAP_USER" >/dev/null 2>&1 || die "getent 查不到 LDAP 帳號 $LDAP_USER,沒有刪 $USER_NAME"
! awk -F: -v u="$LDAP_USER" '$1==u{f=1} END{exit !f}' /etc/passwd || die "$LDAP_USER 是本機帳號,不能用來確認 LDAP,沒有刪 $USER_NAME"
log "管理帳號 $ADMIN 檢查通過,LDAP 帳號 $LDAP_USER 查得到"

deps="$(dependencies)" || die "無法檢查依賴，沒有刪 $USER_NAME"
[ -z "$deps" ] || die "以下檔案仍依賴 $USER_NAME，沒有刪除帳號
$deps"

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
out="$(userdel -r "$USER_NAME" 2>&1)" || { printf '%s\n' "$out" >&2; die "userdel -r $USER_NAME 失敗,看上面的訊息"; }
[ -z "$out" ] || grep -v 'mail spool' <<< "$out" >&2 || true
! awk -F: -v u="$USER_NAME" '$1==u{f=1} END{exit !f}' /etc/passwd || die "$USER_NAME 沒有刪掉(userdel 失敗)"
[ -z "$home" ] || [ "$home" = / ] || [ ! -e "$home" ] || die "$USER_NAME 已刪除,但家目錄 $home 還在"
log "已刪除 $USER_NAME"
refresh_audit
