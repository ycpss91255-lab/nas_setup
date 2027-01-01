#!/usr/bin/env bash
set -euo pipefail

die() { echo "錯誤：$*" >&2; exit 1; }
usage() { echo "用法：sudo bash session-key.sh here|check|remove --user NAME --pubkey FILE"; exit "${1:-1}"; }

cmd="${1:-}"; user=""; pubkey=""
case "$cmd" in here|check|remove) shift ;; -h|--help|help) usage 0 ;; *) usage ;; esac
while [ $# -gt 0 ]; do
    case "$1" in
        --user) user="${2:?要給帳號}"; shift 2 ;;
        --pubkey) pubkey="${2:?要給公鑰檔}"; shift 2 ;;
        *) usage ;;
    esac
done
[ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
[[ "$user" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "--user 不合規則：$user"
entry="$(getent passwd "$user")" || die "查不到帳號 $user"
IFS=: read -r name _ uid _ _ home _ <<< "$entry"
[ "$name" = "$user" ] && [ "$uid" -ge 1000 ] || die "$user 的帳號不符或 UID 小於 1000"
awk -F: -v u="$user" '$1==u{found=1} END{exit found}' /etc/passwd || die "$user 是本機帳號"
[[ "$home" = /* && "$home" != / ]] || die "$user 的家目錄路徑不正確"
[ -f "$pubkey" ] && [ -r "$pubkey" ] || die "讀不到公鑰檔：$pubkey"
key="$(cat "$pubkey")"
[[ "$key" != *$'\n'* && "$key" =~ ^(ssh-|ecdsa-|sk-) ]] && ssh-keygen -lf - <<< "$key" >/dev/null 2>&1 || die "$pubkey 要有一把 SSH 公鑰"
if [ "$cmd" = here ] && [ ! -d "$home" ]; then mkhomedir_helper "$user" 0077; fi
[ -d "$home" ] || die "找不到 $user 的家目錄 $home"

runuser -u "$user" -- bash -s -- "$cmd" "$home" "$uid" "$key" <<'SH'
set -euo pipefail
die() { echo "錯誤：$*" >&2; exit 1; }
cmd="$1"; dir="$2/.ssh"; uid="$3"; key="$4"; f="$dir/authorized_keys"
[ "$(id -u)" = "$uid" ] || die "執行帳號的 UID 不符"
umask 077
[ ! -L "$dir" ] || die "$dir 是符號連結"
if [ "$cmd" = here ]; then
    mkdir -p "$dir"
    chmod 700 "$dir"
fi
[ ! -L "$f" ] || die "$f 是符號連結"
[ ! -e "$f" ] || [ -f "$f" ] || die "$f 不是一般檔案"
if [ "$cmd" = here ]; then
    [ -f "$f" ] || : > "$f"
    chmod 600 "$f"
fi
if [ "$cmd" = remove ] && [ ! -e "$f" ]; then exit 0; fi
[ -f "$f" ] && [ -r "$f" ] || die "讀不到 $f"
read -r kind body _ <<< "$key"
lines="$(awk -v k="$kind" -v b="$body" '
    /^[[:space:]]*#/ {next}
    $1!=k {sub(/^[[:space:]]*([^"[:space:]]|"([^"\\]|\\.)*")+[[:space:]]+/, "")}
    $1==k && $2==b {print NR "d"}
' "$f")"
case "$cmd" in
    here)
        if [ -z "$lines" ]; then
            [ ! -s "$f" ] || [ -z "$(tail -c 1 "$f")" ] || echo >> "$f"
            printf '%s\n' "$key" >> "$f"
        fi ;;
    check)
        [ -d "$dir" ] && [ -f "$f" ] && [ "$(stat -c %u:%a "$dir")" = "$uid:700" ] && [ "$(stat -c %u:%a "$f")" = "$uid:600" ] || die "$dir 或 $f 的擁有者或權限不正確"
        [ -n "$lines" ] || die "$f 缺少指定的公鑰" ;;
    remove)
        [ -z "$lines" ] || sed -i "$lines" "$f" ;;
esac
SH
