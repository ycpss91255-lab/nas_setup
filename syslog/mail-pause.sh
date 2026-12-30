#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'HELP'
用法：
  bash syslog/mail-pause.sh pause [分鐘] --nas SSH名稱 [--password-file FILE]
  bash syslog/mail-pause.sh resume --nas SSH名稱 [--password-file FILE]
  bash syslog/mail-pause.sh status --nas SSH名稱
  bash syslog/mail-pause.sh -h | --help

pause 暫停寄信 1 至 120 分鐘，預設 30 分鐘，到期自動恢復。
resume 立即恢復寄信並刪除暫停狀態檔。status 查詢寄信狀態與自動恢復時間。
暫停或恢復時，請在終端機輸入管理員密碼，或提供權限為 600 或 400 的密碼檔。
HELP
}

die() {
    printf '錯誤：%s\n' "$1" >&2
    exit 1
}

invalid() {
    usage >&2
    die "$1"
}

action=${1-}
minutes=30
case "$action" in
    -h|--help) usage; exit 0 ;;
    pause|resume|status) shift ;;
    *) invalid '請指定有效的動作' ;;
esac

if [[ $action == pause && $# -gt 0 && ${1-} != --* ]]; then
    [[ $1 =~ ^0*([1-9][0-9]?|1[01][0-9]|120)$ ]] || invalid '分鐘必須是 1 至 120 的整數'
    minutes=${BASH_REMATCH[1]}
    shift
fi

nas=
password_file=
while (( $# )); do
    [[ $# -ge 2 && -n $2 && $2 != --* ]] || invalid '選項或參數有誤'
    case "$1" in
        --nas)
            [[ -z $nas ]] || invalid '請勿重複指定 NAS'
            nas=$2 ;;
        --password-file)
            [[ $action != status && -z $password_file ]] || invalid '密碼檔選項使用錯誤'
            password_file=$2 ;;
        *) invalid '未知的選項' ;;
    esac
    shift 2
done
[[ $nas =~ ^[A-Za-z0-9._@-]+$ && $nas != -* ]] || invalid '請指定有效的 NAS SSH 名稱'

if [[ $action != status ]]; then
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

timestamp=$(date +%Y%m%d-%H%M%S)
ssh_args=("$nas" "bash -s -- $action $minutes $timestamp")
{
    if [[ $action != status ]]; then
        printf 'IFS= read -r PW\n%s\n' "$password"
    fi
    cat <<'REMOTE'
set -euo pipefail
action=$1
minutes=$2
config=/etc/config/syslog_server.conf
cron=/etc/config/crontab
state=/etc/config/nas_setup-mail-pause.until
py=/usr/local/Python3/bin/python3
lock=/var/run/nas_setup-mail-pause.lock

admin() {
    printf '%s\n' "$PW" | sudo -S -p '' "$@"
}

if [[ $action != status ]]; then
    sudo -k
    printf '%s\n' "$PW" | sudo -S -p '' true
    admin touch "$lock"
    exec 9<"$lock"
    "$py" -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX)'
    backup=$(admin mktemp -d "/share/nas-backup/syslog-mail-$action-$3-XXXXXX")
    admin chmod 700 "$backup"
    admin cp "$config" /etc/rsyslog.conf "$cron" "$backup/"
    admin chmod 600 "$backup/syslog_server.conf" "$backup/rsyslog.conf" "$backup/crontab"

    if [[ $action == resume ]]; then
        admin /sbin/setcfg Global "alert mail" TRUE -f "$config"
        admin /etc/init.d/rsyslog.sh restart 9<&-
        admin rm -f "$state"
    else
        job="* * * * * [ -f $state ] && { touch $lock && ( $py -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)' 2>/dev/null && [ -f $state ] && [ \"\$(date +\%s)\" -ge \"\$(cat $state)\" ] && /sbin/setcfg Global \"alert mail\" TRUE -f $config && /etc/init.d/rsyslog.sh restart >/dev/null 2>&1 9<&- && rm -f $state ) 9<$lock; } || : #nas_setup-mail-pause"
        if ! admin grep -Fxq -- "$job" "$cron"; then
            admin cp "$cron" "$backup/crontab.new"
            admin sed -i '/#nas_setup-mail-pause$/d' "$backup/crontab.new"
            admin sh -c '
                if [ -n "$(tail -c 1 "$2")" ]; then printf "\n" >> "$2"; fi
                printf "%s\n" "$1" >> "$2"
            ' sh "$job" "$backup/crontab.new"
            admin /usr/bin/crontab "$backup/crontab.new"
            admin sh -c 'cat "$1" > "$2"' sh "$backup/crontab.new" "$cron"
        fi
        now=$(date +%s)
        epoch=$(( (now / 60 + minutes + 1) * 60 ))
        admin sh -c 'printf "%s\n" "$1" > "$2"' sh "$epoch" "$state"
        admin /sbin/setcfg Global "alert mail" FALSE -f "$config"
        admin /etc/init.d/rsyslog.sh restart 9<&-
    fi
fi

value=$(/sbin/getcfg Global "alert mail" -f "$config")
printf 'alert mail：%s\n' "$value"
awk 'index($0, "?mailDirFile") {n++} END {print "?mailDirFile 行數：" n+0}' /etc/rsyslog.conf
if [[ -f $state ]]; then
    until_date=$(date -d "@$(<"$state")")
    printf '自動恢復時間：%s\n' "$until_date"
else
    printf '沒有暫停\n'
fi
REMOTE
} | ssh "${ssh_args[@]}"
