#!/bin/bash
set -e
umask 077
[[ ( $# == 2 || $# == 3 ) && $1 == /* && $2 =~ [^[:space:]] ]] || exit 1
dir=$1
items=$dir/expiry-items.conf
if [[ $# == 3 ]]; then
    target=$3
    parent=$(dirname "$target")
    [[ $target == /* && -d $parent ]] || exit 1
    [[ $parent -ef $dir && ${target##*/} == expiry-items.conf ]] && exit 1
    [[ ! -d $items && ! -L $target ]] || exit 1
    if [[ -e $target ]]; then
        [[ -f $target ]] || exit 1
        if [[ -f $items && ! -L $items ]] && ! cmp -s "$items" "$target"; then
            printf '兩份到期項目清單不同，請先合併後再安裝。\n' >&2
            exit 1
        fi
    else
        tmp=$(mktemp "$parent/.expiry-items.XXXXXX")
        trap 'rm -f "$tmp"' EXIT
        if [[ -f $items && ! -L $items ]]; then
            cat "$items" > "$tmp"
        fi
        ln "$tmp" "$target"
    fi
fi
mkdir -p "$dir"
if [[ $# == 3 ]]; then
    if [[ ! -L $items || $(readlink "$items") != "$target" ]]; then
        if [[ -f $items && ! -L $items ]]; then cmp -s "$items" "$target"; fi
        ln -s "$target" "$items.new.$$"
        mv -f "$items.new.$$" "$items"
    fi
elif [[ ! -e $items && ! -L $items ]]; then
    : > "$items"
fi
cp "$(dirname "$0")/expiry-reminder.sh" "$dir/"
printf 'SYSLOG_HOST=%s\nSYSLOG_PORT=514\n' "$2" > "$dir/expiry-reminder.conf"

cron=${EXPIRY_CRONTAB:-/etc/config/crontab}
cp -p "$cron" "$cron.new"
sed -i '/#nas_setup-expiry-reminder$/d' "$cron.new"
if [[ -n $(tail -c 1 "$cron.new") ]]; then
    printf '\n' >> "$cron.new"
fi
printf '0 9 * * * /bin/bash %q >/dev/null 2>&1 #nas_setup-expiry-reminder\n' "$dir/expiry-reminder.sh" >> "$cron.new"
crontab "$cron.new" || { rm -f "$cron.new"; exit 1; }
mv -f "$cron.new" "$cron"
