#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'HELP'
用法：
  bash sim-watchdog/deploy.sh install --nas SSH名稱 [--conf FILE] [--password-file FILE]
  bash sim-watchdog/deploy.sh check --nas SSH名稱 [--conf FILE]
  bash sim-watchdog/deploy.sh remove --nas SSH名稱 [--conf FILE] [--password-file FILE]

安裝或移除時請輸入 NAS 管理員密碼，或提供權限為 600 或 400 的密碼檔。
檢查排程、檔案與監控狀態不需要管理員密碼。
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
conf=
password_file=
while (( $# )); do
    [[ $# -ge 2 && -n $2 && $2 != --* ]] || invalid
    case $1 in
        --nas) [[ -z $nas ]] || invalid; nas=$2 ;;
        --conf) [[ -z $conf ]] || invalid; conf=$2 ;;
        --password-file) [[ $action != check && -z $password_file ]] || invalid; password_file=$2 ;;
        *) invalid ;;
    esac
    shift 2
done
[[ $nas =~ ^[A-Za-z0-9._@-]+$ && $nas != -* ]] || invalid
dir=$(dirname "$0")
conf=${conf:-$dir/sim-watchdog.conf}
script=$dir/sim-watchdog.sh
[[ -f $conf && -r $conf ]] || die '無法讀取設定檔'

config_path() {
    local path
    path=$(sed -n "s/^$1=//p" "$conf")
    [[ $path =~ ^/[A-Za-z0-9._/-]+$ && $path != *..* && $path =~ [A-Za-z0-9_-] ]] || die "$1 路徑無效"
    while [[ $path == */ || $path == */. ]]; do path=${path%?}; done
    printf '%s' "$path"
}

target=$(config_path INSTALL_DIR)
outage=$(config_path OUTAGE_DIR)
secret=$(config_path ROUTER_PASSWORD_FILE)

if [[ $action == install ]]; then
    key=$(
        . "$conf" >/dev/null 2>&1 || exit 1
        for key in PING_TARGETS SYSLOG_HOST ROUTER_URL ROUTER_USER; do
            value=${!key-}
            if [[ -z ${value//[[:space:]]/} ]]; then
                printf '%s' "$key"
                break
            fi
        done
    ) || die '無法載入設定檔'
    [[ -z $key ]] || die "$key 不可空白"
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

digest() {
    sha256sum < "$1" | awk '{print $1}'
}

{
    if [[ $action != check ]]; then
        printf 'IFS= read -r PW\n%s\n' "$password"
    fi
    printf 'target=%s\noutage=%s\nsecret=%s\n' "$target" "$outage" "$secret"
    if [[ $action != remove ]]; then
        printf 'script_hash=%s\nconf_hash=%s\n' "$(digest "$script")" "$(digest "$conf")"
    fi
    if [[ $action == install ]]; then
        printf 'script_data=%s\nconf_data=%s\n' "$(base64 < "$script" | tr -d '\n')" "$(base64 < "$conf" | tr -d '\n')"
    fi
    cat <<'REMOTE'
set -euo pipefail
action=$1
cron=/etc/config/crontab
script=$target/sim-watchdog.sh
conf=$target/sim-watchdog.conf
state=$target/state/state
marker='#nas_setup-sim-watchdog'
job="* * * * * /bin/bash $script run >/dev/null 2>&1 $marker"

report() {
    local label=$1
    shift
    if "$@"; then
        printf 'ok  %s\n' "$label"
    else
        printf 'NG  %s\n' "$label"
        result=1
    fi
}

same_hash() {
    local hash
    [[ -r $1 ]] || return 1
    hash=$(sha256sum < "$1") || return 1
    [[ ${hash%% *} == "$2" ]]
}

fresh() {
    local tick
    [[ -r $state ]] || return 1
    tick=$(sed -n 's/^last_tick=//p' "$state") || return 1
    [[ $tick =~ ^[0-9]+$ ]] && (( $(date +%s) - tick <= 180 ))
}

if [[ $action == check ]]; then
    result=0
    report 排程 awk -v job="$job" '/#nas_setup-sim-watchdog$/ {count++; if ($0 == job) exact=1} END {exit !(count==1 && exact)}' "$cron"
    report 監控腳本 same_hash "$script" "$script_hash"
    report 設定檔 same_hash "$conf" "$conf_hash"
    report 最近三分鐘內執行 fresh
    if [[ -r $state ]]; then cat "$state"; fi
    exit "$result"
fi

admin() {
    printf '%s\n' "$PW" | sudo -S -p '' "$@"
}

safe_dir() {
    admin bash -c '[[ ! -L $1 && ( ! -e $1 || ( -d $1 && -O $1 ) ) ]]' bash "$1" || {
        echo "目錄為符號連結、類型或擁有者錯誤：$1" >&2
        exit 1
    }
}

upload() {
    admin sh -ec '
        tmp=$(mktemp "$1.XXXXXX")
        printf %s "$2" | base64 -d > "$tmp"
        hash=$(sha256sum < "$tmp")
        if [ "${hash%% *}" != "$3" ]; then
            rm -f "$tmp"
            echo "檔案校驗失敗：$1" >&2
            exit 1
        fi
        chmod "$4" "$tmp"
        mv -f "$tmp" "$1"
    ' sh "$@"
}

sudo -k
if [[ $action == install ]]; then
    admin test -f "$secret" || { echo '找不到路由器管理員密碼檔' >&2; exit 1; }
fi
backup=$(admin mktemp -d "/share/nas-backup/sim-watchdog-$action-$(date +%Y%m%d-%H%M%S)-XXXXXX")
admin chmod 700 "$backup"
admin cp "$cron" "$backup/"
safe_dir "$target"
if [[ $action == install ]]; then
    safe_dir "$target/state"
    admin mkdir -p "$target/state"
    admin chmod 755 "$target" "$target/state"
    upload "$script" "$script_data" "$script_hash" 755
    upload "$conf" "$conf_data" "$conf_hash" 644
    admin mkdir -p -m 700 "$outage"
fi

admin cp -p "$cron" "$cron.new"
admin sed -i '/#nas_setup-sim-watchdog$/d' "$cron.new"
if [[ $action == install ]]; then
    admin sh -c '
        if [ -n "$(tail -c 1 "$2")" ]; then printf "\n" >> "$2"; fi
        printf "%s\n" "$1" >> "$2"
    ' sh "$job" "$cron.new"
fi
admin /usr/bin/crontab "$cron.new" || { admin rm -f "$cron.new"; exit 1; }
admin mv -f "$cron.new" "$cron"

if [[ $action == remove ]]; then
    admin rm -f "$script" "$conf"
    admin rm -rf "$target/state"
    if admin test -d "$target"; then admin rmdir "$target"; fi
    printf '已保留斷線存證於 %s\n' "$outage"
fi
REMOTE
} | ssh "$nas" "bash -s -- $action"
