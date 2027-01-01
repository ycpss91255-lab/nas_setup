#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'HELP'
用法：
  bash install-log-cleanup.sh install --nas SSH名稱 --host NAS內網IP [--days 天數] [--percent 百分比] [--password-file 密碼檔]
  bash install-log-cleanup.sh check --nas SSH名稱
  bash install-log-cleanup.sh remove --nas SSH名稱 [--password-file 密碼檔]
HELP
}

die() {
    printf '錯誤：%s\n' "$1" >&2
    exit 1
}

invalid() {
    usage >&2
    exit 1
}

action=${1-}
case $action in
    -h|--help) usage; exit 0 ;;
    install|check|remove) shift ;;
    *) invalid ;;
esac
nas=
host=
days=180
percent=90
password_file=
while (( $# )); do
    [[ $# -ge 2 && -n $2 && $2 != --* ]] || invalid
    case $1 in
        --nas) nas=$2 ;;
        --host) host=$2 ;;
        --days) days=$2 ;;
        --percent) percent=$2 ;;
        --password-file) [[ $action != check ]] || invalid; password_file=$2 ;;
        *) invalid ;;
    esac
    shift 2
done
[[ $nas =~ ^[A-Za-z0-9._@-]+$ && $nas != -* ]] || invalid
if [[ $action == install ]]; then
    octet='(0|[1-9][0-9]?|1[0-9]{2}|2[0-4][0-9]|25[0-5])'
    [[ $host =~ ^$octet([.]$octet){3}$ && $host != 127.* && $host != 0.0.0.0 ]] ||
        die '--host 請填 NAS 的內網 IPv4 位址'
    [[ $days =~ ^[1-9][0-9]*$ && $percent =~ ^[1-9][0-9]?$ ]] || invalid
fi
script=$(dirname "$0")/log-cleanup.py
if [[ $action != remove ]]; then
    hash=$(sha256sum < "$script")
fi
if [[ $action == install ]]; then
    data=$(base64 < "$script" | tr -d '\n')
fi

if [[ $action != check ]]; then
    password=
    if [[ -n $password_file ]]; then
        [[ -f $password_file && -r $password_file ]] || die '無法讀取密碼檔'
        mode=$(stat -Lc '%a' -- "$password_file") || die '無法取得密碼檔權限'
        [[ $mode == 600 || $mode == 400 ]] || die '密碼檔權限必須是 600 或 400'
        IFS= read -r password < "$password_file" || [[ -n $password ]] || die '無法讀取密碼'
    else
        IFS= read -rs -p 'NAS 管理員密碼：' password </dev/tty || die '無法從終端機讀取密碼，請使用 --password-file'
        printf '\n' >&2
    fi
    [[ -n $password ]] || die '密碼不可空白'
fi

{
    if [[ $action != check ]]; then
        printf 'IFS= read -r PW\n%s\n' "$password"
    fi
    if [[ $action != remove ]]; then
        printf 'expected=%s\n' "${hash%% *}"
    fi
    if [[ $action == install ]]; then
        printf 'data=%s\nhost=%s\ndays=%s\npercent=%s\n' "$data" "$host" "$days" "$percent"
    fi
    cat <<'REMOTE'
set -euo pipefail
action=$1
cron=/etc/config/crontab
container=$(readlink -f /share/Container)
parent=$(dirname "$container")
[[ $parent =~ ^/[A-Za-z0-9_./-]+$ ]] || exit 1
target=$parent/log-cleanup
script=$target/log-cleanup.py
state=$target/state
python=/usr/local/Python3/bin/python3
account=$(id -un)
if [[ $action == install && $(id -u) == 0 ]]; then
    echo '請用 UID 非 0 的帳號登入 NAS' >&2
    exit 1
fi
[[ $account =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || exit 1
marker='#nas_setup-log-cleanup'
prefix="$python -I $script --dir /share/syslog --state $state/history.json"

if [[ $action == check ]]; then
    lines=$(grep '#nas_setup-log-cleanup$' "$cron") || { echo '找不到清理排程' >&2; exit 1; }
    read -r host days_arg days percent_arg percent rest <<< "${lines#* --host }"
    [[ $host =~ ^[0-9.]+$ && $days =~ ^[1-9][0-9]*$ && $percent =~ ^[1-9][0-9]?$ ]] || exit 1
fi
if [[ $action != remove ]]; then
    command="$prefix --host $host --days $days --percent $percent --user $account"
    full="7 * * * * $command $marker"
    space="0-6,8-59 * * * * $command --space-only $marker"
    job="$full"$'\n'"$space"
fi
if [[ $action == check ]]; then
    [[ $lines == "$job" || $lines == "$space"$'\n'"$full" ]] || { echo '清理排程不符' >&2; exit 1; }
    hash=$(sha256sum < "$script")
    [[ ${hash%% *} == "$expected" ]] || { echo '清理腳本校驗失敗' >&2; exit 1; }
    [[ -d $state && ! -L $state && -O $state && -w $state ]] || { echo '狀態目錄異常' >&2; exit 1; }
    echo '排程、清理腳本及狀態目錄正常，開始試跑'
    exec "$python" -I "$script" --dir /share/syslog --state "$state/history.json" \
        --host "$host" --days "$days" --percent "$percent" --user "$account" --dry-run
fi

admin() {
    printf '%s\n' "$PW" | sudo -S -p '' "$@"
}

sudo -k
[[ $action == remove ]] || admin bash -c '
    mode=$(stat -c %a "$1") || exit 1
    [[ -d $1 && -O $1 ]] && (( (8#$mode & 022) == 0 ))
' bash "$parent" || {
    echo "安裝目錄的上層擁有者或權限錯誤：$parent" >&2
    exit 1
}
admin bash -c '[[ ! -L $1 && ( ! -e $1 || ( -d $1 && -O $1 ) ) ]]' bash "$target" || {
    echo "安裝目錄類型或擁有者錯誤：$target" >&2
    exit 1
}
backup=$(admin mktemp -d "/share/nas-backup/log-cleanup-$action-$(date +%Y%m%d-%H%M%S)-XXXXXX")
admin chmod 700 "$backup"
admin cp "$cron" "$backup/"
if [[ $action == install ]]; then
    admin mkdir -p "$target"
    admin chmod 755 "$target"
    admin test ! -L "$state"
    admin mkdir -p "$state"
    admin chmod 700 "$state"
    admin chown -R "$account" "$state"
    admin sh -ec '
        test ! -d "$1"
        tmp=$(mktemp "$1.XXXXXX")
        trap '\''rm -f "$tmp"'\'' EXIT
        printf %s "$2" | base64 -d > "$tmp"
        hash=$(sha256sum < "$tmp")
        if [ "${hash%% *}" != "$3" ]; then
            echo "檔案校驗失敗：$1" >&2
            exit 1
        fi
        chmod 755 "$tmp"
        mv -f "$tmp" "$1"
    ' sh "$script" "$data" "$expected"
fi

admin sh -ec '
    tmp=$(mktemp "$1.XXXXXX")
    trap '\''rm -f "$tmp"'\'' EXIT
    cp -p "$1" "$tmp"
    sed "/#nas_setup-log-cleanup$/d" "$1" > "$tmp"
    if [ -n "$2" ]; then
        if [ -n "$(tail -c 1 "$tmp")" ]; then printf "\n" >> "$tmp"; fi
        printf "%s\n" "$2" >> "$tmp"
    fi
    /usr/bin/crontab "$tmp"
    mv -f "$tmp" "$1"
' sh "$cron" "${job-}"

if [[ $action == remove ]]; then
    admin rm -f "$script"
    admin rm -rf "$state"
    if admin test -d "$target"; then admin rmdir "$target"; fi
fi
REMOTE
} | ssh "$nas" "bash -s -- $action"
