#!/usr/bin/env bash
set +ax
set -euo pipefail

action=${1:-}
case "$action" in
    install|check|remove) shift ;;
    *) echo "Usage: $0 install|check|remove --nas HOST [options]" >&2; exit 2 ;;
esac
unset ADMIN_USER
NAS="" ADMIN_USER="" ADMIN_PASSWORD_FILE="" SHARE_USER="" SHARE_PASSWORD_FILE="" SHARE_PATH=""
NAS_PYTHON=/usr/local/Python3/bin/python3
deny=
while (($#)); do
    case "$1" in
        --admin-user-stdin)
            IFS= read -r ADMIN_USER || exit 2
            set -- --admin-user "$ADMIN_USER" "${@:2}" ;;
        --nas|--admin-user|--admin-password-file|--share-user|--share-password-file|--share-path|--nas-python) ;;
        --deny-share) [[ $action == install ]] || { echo "Unknown option $1" >&2; exit 2; } ;;
        *) echo "Unknown option $1" >&2; exit 2 ;;
    esac
    [[ -n ${2:-} && $2 != --* ]] || { echo "Missing value for $1" >&2; exit 2; }
    [[ $2 != *[[:cntrl:]]* && $2 != *"'"* && $2 != *'"'* && $2 != *\\* && $2 != *..* ]] ||
        { echo "Invalid $1" >&2; exit 1; }
    case "$1" in
        --nas) [[ $2 =~ ^[A-Za-z0-9._@-]+$ && $2 != -* ]] ;;
        --admin-user|--share-user|--deny-share)
            [[ $2 =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*$ ]] ;;
        --share-path) [[ $2 =~ ^/[^/]+/[^/]+ && $2/ != */./* && $2 != *//* ]] ;;
        *) [[ $2 == /* ]] ;;
    esac || { echo "Invalid $1" >&2; exit 1; }
    if [[ $1 == --deny-share ]]; then
        deny+=" --deny-share '$2'"
    else
        key=${1#--}
        key=${key^^}
        printf -v "${key//-/_}" %s "$2"
    fi
    shift 2
done
for option in nas admin-user share-user share-password-file share-path; do
    key=${option^^}
    key=${key//-/_}
    [[ -n ${!key} ]] || { echo "Missing --$option" >&2; exit 2; }
done
[[ $ADMIN_USER != "$SHARE_USER" && $SHARE_USER == *[!0-9]* ]] || { echo "Invalid --share-user" >&2; exit 1; }
unset admin_pw
if [[ -n $ADMIN_PASSWORD_FILE ]]; then
    [[ -f $ADMIN_PASSWORD_FILE && $(stat -L -c %a -- "$ADMIN_PASSWORD_FILE") == 600 ]] ||
        { echo "管理員密碼檔須存在且權限為 600" >&2; exit 1; }
    IFS= read -r admin_pw < "$ADMIN_PASSWORD_FILE" || [[ -n ${admin_pw:-} ]] ||
        { echo "Invalid --admin-password-file" >&2; exit 1; }
else
    IFS= read -rs -p "NAS 管理員密碼：" admin_pw < /dev/tty || { echo "無法讀取管理員密碼" >&2; exit 1; }
    echo >&2
fi
[[ -n $admin_pw ]] || { echo "管理員密碼不可為空" >&2; exit 1; }

read -ra ssh_cmd <<< "${SSH:-ssh -T}"
command="set +ax
set -e
umask 077
unset admin_name admin_pw
IFS= read -r admin_name
IFS= read -r admin_pw
tmp=\$(mktemp -d)
trap 'rm -rf \"\$tmp\"' EXIT
tar -xf - -C \"\$tmp\"
printf '%s\\n' \"\$admin_name\" \"\$admin_pw\" | PYTHONUTF8=1 '$NAS_PYTHON' -B -c '
import os, runpy, sys
del sys.argv[0]
sys.path.insert(0, os.path.dirname(sys.argv[0]))
sys.argv.extend([\"--admin-user\", sys.stdin.buffer.readline().decode().rstrip()])
runpy.run_path(sys.argv[0], run_name=\"__main__\")
' \"\$tmp/share_account.py\" '$action' --share-user '$SHARE_USER' --share-password-file '$SHARE_PASSWORD_FILE' --share-path '$SHARE_PATH'$deny"
cd "$(dirname "$0")"
{
    printf '%s\n' "$ADMIN_USER" "$admin_pw"
    tar -cf - share_account.py -C ../radius share_link.py
} | "${ssh_cmd[@]}" "$NAS" "$command"
