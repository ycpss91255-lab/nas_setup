#!/bin/bash
set -e
umask 077
[[ $# == 2 && $1 == /* && $2 =~ [^[:space:]] ]] || exit 1
dir=$1
if [[ ! -d $dir ]]; then
    mkdir -p "$dir"
    chmod 700 "$dir"
fi
mode=$(stat -L -c %a "$dir")
[[ -O $dir ]] && (( ! (8#$mode & 022) )) || exit 1
for file in "$dir/perm-check.sh" "$dir/perm-check.conf" "$dir/perm-items.conf"; do
    if [[ -L $file || ( -e $file && ! -O $file ) ]]; then
        exit 1
    fi
done
rm -f "$dir/perm-check.sh" "$dir/perm-check.conf"
cp "$(dirname "$0")/perm-check.sh" "$dir/"
printf 'SYSLOG_HOST=%s\nSYSLOG_PORT=514\n' "$2" > "$dir/perm-check.conf"
if [[ -e $dir/perm-items.conf ]]; then
    rm -f "$dir/perm-items.conf.new"
    cat "$dir/perm-items.conf" > "$dir/perm-items.conf.new"
    mv -f "$dir/perm-items.conf.new" "$dir/perm-items.conf"
else
    : > "$dir/perm-items.conf"
fi
chmod 600 "$dir/perm-check.sh" "$dir/perm-check.conf" "$dir/perm-items.conf"

cron=${PERM_CRONTAB:-/etc/config/crontab}
cp -p "$cron" "$cron.new"
sed -i '/#nas_setup-perm-check$/d' "$cron.new"
if [[ -n $(tail -c 1 "$cron.new") ]]; then
    printf '\n' >> "$cron.new"
fi
printf '0 9 * * * /bin/bash %q >/dev/null 2>&1 #nas_setup-perm-check\n' "$dir/perm-check.sh" >> "$cron.new"
crontab "$cron.new" || { rm -f "$cron.new"; exit 1; }
mv -f "$cron.new" "$cron"
