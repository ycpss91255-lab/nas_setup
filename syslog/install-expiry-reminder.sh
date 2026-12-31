#!/bin/bash
set -e
umask 077
[[ $# == 2 && $1 == /* && $2 =~ [^[:space:]] ]] || { echo '用法：sudo bash install-expiry-reminder.sh 安裝目錄(絕對路徑) NAS區網IP' >&2; exit 1; }
dir=$1
mkdir -p "$dir"
chmod 700 "$dir"
cp "$(dirname "$0")/expiry-reminder.sh" "$dir/"
printf 'SYSLOG_HOST=%s\nSYSLOG_PORT=514\n' "$2" > "$dir/expiry-reminder.conf"
if [[ ! -e $dir/expiry-items.conf ]]; then
    : > "$dir/expiry-items.conf"
fi

cron=${EXPIRY_CRONTAB:-/etc/config/crontab}
cp -p "$cron" "$cron.new"
sed -i '/#nas_setup-expiry-reminder$/d' "$cron.new"
if [[ -n $(tail -c 1 "$cron.new") ]]; then
    printf '\n' >> "$cron.new"
fi
printf '0 9 * * * /bin/bash %q >/dev/null 2>&1 #nas_setup-expiry-reminder\n' "$dir/expiry-reminder.sh" >> "$cron.new"
crontab "$cron.new" || { rm -f "$cron.new"; exit 1; }
mv -f "$cron.new" "$cron"
