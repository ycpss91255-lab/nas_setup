#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'HELP'
用法：
  bash sim-watchdog/deploy.sh install --nas SSH名稱 [--conf FILE] [--password-file FILE] [--router-password-file FILE]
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
router_password_file=
while (( $# )); do
    [[ $# -ge 2 && -n $2 && $2 != --* ]] || invalid
    case $1 in
        --nas) [[ -z $nas ]] || invalid; nas=$2 ;;
        --conf) [[ -z $conf ]] || invalid; conf=$2 ;;
        --router-password-file) [[ $action == install && -z $router_password_file ]] || invalid; router_password_file=$2 ;;
        --password-file) [[ $action != check && -z $password_file ]] || invalid; password_file=$2 ;;
        *) invalid ;;
    esac
    shift 2
done
[[ $nas =~ ^[A-Za-z0-9._@-]+$ && $nas != -* ]] || invalid
dir=$(dirname "$0")
conf=${conf:-$dir/sim-watchdog.conf}
script=$dir/sim-watchdog.sh

valid_path() {
    [[ $1 =~ ^/[A-Za-z0-9._/-]+$ && $1 != *..* && $1 =~ [A-Za-z0-9_-] ]]
}

valid_host() {
    local label='[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?' part
    if [[ $1 == *:* ]]; then
        [[ $1 =~ ^[0-9A-Fa-f:]+$ && $1 != *:::* && ${1#*::} != *::* ]] || return 1
        [[ $1 != :* || $1 == ::* ]] && [[ $1 != *: || $1 == *:: ]] || return 1
        local address=$1
        set -- ${address//:/ }
        for part in "$@"; do (( ${#part} <= 4 )) || return 1; done
        if [[ $address == *::* ]]; then (( $# < 8 )); else (( $# == 8 )); fi
        return
    fi
    [[ $1 =~ ^$label(\.$label)*$ ]] || return 1
    if [[ $1 =~ ^[0-9.]+$ ]]; then
        [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
        for part in ${1//./ }; do
            (( 10#$part <= 255 )) || return 1
        done
    fi
}

valid_answer() {
    local host port url='^https?://([A-Za-z0-9.-]+|\[[0-9A-Fa-f:]+\])(:([0-9]{1,5}))?$'
    case $1 in
        INSTALL_DIR) valid_path "$2" ;;
        ROUTER_URL)
            [[ $2 =~ $url ]] || return 1
            host=${BASH_REMATCH[1]}
            port=${BASH_REMATCH[3]-}
            if [[ $host == \[* ]]; then
                [[ $host == *:* ]] || return 1
                host=${host:1:${#host}-2}
            fi
            valid_host "$host" || return 1
            [[ -z $port ]] || (( 10#$port > 0 && 10#$port <= 65535 )) ;;
        ROUTER_USER) [[ $2 =~ ^[A-Za-z0-9._@-]+$ ]] ;;
        PING_TARGETS)
            [[ $2 =~ ^[A-Za-z0-9.:-]+(\ +[A-Za-z0-9.:-]+)*$ ]] || return 1
            for host in $2; do valid_host "$host" || return 1; done ;;
        SYSLOG_HOST)
            valid_host "$2" && [[ ! $2 =~ ^[0:]+1?$ && $2 != 127.* && $2 != 0.0.0.0 && $2 != [Ll][Oo][Cc][Aa][Ll][Hh][Oo][Ss][Tt] ]] ;;
    esac
}

ask() {
    local answer default=${3-}
    while true; do
        printf '%s%s：' "$1" "${default:+ [$default]}" >&3
        IFS= read -r answer <&3 || die '設定中斷'
        answer=${answer:-$default}
        if valid_answer "$1" "$answer"; then
            printf -v "$1" '%s' "$answer"
            return
        fi
        printf '%s 無效，%s\n' "$1" "$2" >&3
    done
}

create_config() (
    local LC_ALL=C example=$dir/sim-watchdog.conf.example tmp
    exec 3<>/dev/tty || die '沒有終端機，請先準備設定檔並用 --conf 指定'
    . "$example"
    ask INSTALL_DIR '請輸入不含 .. 的絕對路徑' "$INSTALL_DIR"
    ask ROUTER_URL '請輸入 http 或 https 網址，可含連接埠，結尾不加斜線'
    ask ROUTER_USER '只可用英數字及 ._@-' "$ROUTER_USER"
    ask PING_TARGETS '請用空格分隔主機名稱或 IP' "$PING_TARGETS"
    ask SYSLOG_HOST '請輸入 NAS 的區網位址，不可使用本機位址'
    umask 077
    tmp=$(mktemp "$conf.XXXXXX")
    trap 'rm -f "$tmp"' EXIT
    trap 'exit 1' HUP INT TERM
    sed -e "s|^INSTALL_DIR=.*|INSTALL_DIR=$INSTALL_DIR|" \
        -e "s|^ROUTER_URL=.*|ROUTER_URL=$ROUTER_URL|" \
        -e "s|^ROUTER_USER=.*|ROUTER_USER=$ROUTER_USER|" \
        -e "s|^PING_TARGETS=.*|PING_TARGETS=\"$PING_TARGETS\"|" \
        -e "s|^SYSLOG_HOST=.*|SYSLOG_HOST=$SYSLOG_HOST|" "$example" > "$tmp"
    ln -T -- "$tmp" "$conf" || die '無法建立設定檔，未覆蓋既有檔案'
)

if [[ $action == install && ! -e $conf && ! -L $conf ]]; then
    create_config
fi
[[ -f $conf && -r $conf ]] || die '無法讀取設定檔'

config_path() {
    local path
    path=$(sed -n "s/^$1=//p" "$conf")
    valid_path "$path" || die "$1 路徑無效"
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

read_password() {
    local file=$1 label=$2 option=$3 mode
    unset password
    password=
    if [[ -n $file ]]; then
        [[ -f $file && -r $file ]] || die '無法讀取密碼檔'
        mode=$(stat -Lc '%a' -- "$file") || die '無法取得密碼檔權限'
        [[ $mode == 600 || $mode == 400 ]] || die '密碼檔權限必須是 600 或 400'
        IFS= read -r password < "$file" || [[ -n $password ]] || die '無法讀取密碼'
    else
        IFS= read -rs -p "${label}密碼：" password </dev/tty || die "無法從終端機讀取密碼，請使用 $option"
        printf '\n' >&2
    fi
    [[ -n $password ]] || die '密碼不可空白'
}

unset nas_password
if [[ $action != check ]]; then
    read_password "$password_file" 'NAS 管理員' --password-file
    nas_password=$password
    unset password
fi

new_secret=0
if [[ $action == install ]]; then
    found=$({
        printf 'unset PW\nIFS= read -r PW || exit 1\n%s\n' "$nas_password"
        printf 'secret=%s\n' "$secret"
        cat <<'PROBE'
sudo -k || exit 1
printf '%s\n' "$PW" | sudo -S -p '' bash -c '
    if [[ -f $1 ]]; then echo yes; else echo no; fi
' bash "$secret"
PROBE
    } | ssh "$nas" 'bash -s -- install') || die '無法驗證 NAS 管理員密碼或檢查密碼檔'
    case $found in
        yes) if [[ -n $router_password_file ]]; then echo '已存在，沿用 NAS 上的密碼檔'; fi ;;
        no)
            read_password "$router_password_file" '路由器管理員' --router-password-file
            new_secret=1 ;;
        *) die '無法確認 NAS 上的密碼檔' ;;
    esac
fi

digest() {
    sha256sum < "$1" | awk '{print $1}'
}

{
    if [[ $action != check ]]; then
        printf 'unset PW\nIFS= read -r PW || exit 1\n%s\n' "$nas_password"
        if [[ $action == install ]]; then
            printf 'new_secret=%s\nunset router_pw\nIFS= read -r router_pw || exit 1\n%s\n' "$new_secret" "${password-}"
        fi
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
    safe_dir "$target"
    safe_dir "$target/state"
    printf '%s\n\n%s\n' "$PW" "$router_pw" | sudo -S -p '' bash -c '
        set -euo pipefail
        umask 077
        secret=$1
        installed=$2
        new_secret=$3
        unset line
        IFS= read -r line
        if [[ -n $line ]]; then IFS= read -r line; fi
        [[ -z $line ]]
        unset line
        work=$(mktemp -d /tmp/sim-watchdog.XXXXXX)
        tmp=
        cleanup() {
            rm -rf "$work"
            if [[ -n $tmp ]]; then rm -f "$tmp"; fi
        }
        trap cleanup EXIT
        trap "exit 1" HUP INT TERM
        unpack() {
            printf %s "$1" | base64 -d > "$2"
            hash=$(sha256sum < "$2")
            [[ ${hash%% *} == "$3" ]] || { echo "檔案校驗失敗：$2" >&2; exit 1; }
        }
        unpack "$4" "$work/conf" "$5"
        credentials() (
            . "$1" || exit 1
            printf "%s\n" "$ROUTER_URL" "$ROUTER_USER" "$ROUTER_PASSWORD_FILE"
        )
        if [[ $new_secret == 0 ]]; then
            [[ -f $secret ]] || { echo "找不到路由器管理員密碼檔" >&2; exit 1; }
            if [[ -f $installed ]] && previous=$(credentials "$installed") &&
                current=$(credentials "$work/conf") && [[ $previous == "$current" ]]; then
                exit 0
            fi
            cat "$secret" > "$work/password"
        else
            IFS= read -r line
            [[ -n $line ]]
            printf "%s\n" "$line" > "$work/password"
            unset line
        fi
        unpack "$6" "$work/watchdog" "$7"
        printf "\nSTATE_DIR=%s\nROUTER_PASSWORD_FILE=%s/password\n" "$work" "$work" >> "$work/conf"
        TMPDIR=$work bash "$work/watchdog" login-test "$work/conf" </dev/null || {
            case $? in
                1) echo "路由器忙碌或連不上" ;;
                2) echo "路由器帳密錯誤" ;;
                3) echo "路由器帳號暫時鎖定" ;;
                *) echo "路由器拒絕登入" ;;
            esac >&2
            exit 1
        }
        if [[ $new_secret == 1 ]]; then
            mkdir -p -m 700 "$(dirname "$secret")"
            tmp=$(mktemp "$secret.XXXXXX")
            cat "$work/password" > "$tmp"
            chmod 600 "$tmp"
            ln -T "$tmp" "$secret" || { echo "無法建立密碼檔，未覆蓋既有檔案" >&2; exit 1; }
        fi
    ' bash "$secret" "$conf" "$new_secret" "$conf_data" "$conf_hash" "$script_data" "$script_hash"
    unset router_pw
fi
backup=$(admin mktemp -d "/share/nas-backup/sim-watchdog-$action-$(date +%Y%m%d-%H%M%S)-XXXXXX")
admin chmod 700 "$backup"
admin cp "$cron" "$backup/"
if [[ $action == remove ]]; then safe_dir "$target"; fi
if [[ $action == install ]]; then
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

if [[ $action == install ]]; then
    printf '設定檔：%s\n檢查指令：bash %q check --nas %q --conf %q\n' "$conf" "$0" "$nas" "$conf"
fi
