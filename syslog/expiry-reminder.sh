#!/bin/bash
set -e
umask 077
cd "$(dirname "$0")"

SYSLOG_HOST=$(sed -n 's/^SYSLOG_HOST=//p' expiry-reminder.conf)
[[ $SYSLOG_HOST =~ [^[:space:]] ]] || exit 1
SYSLOG_PORT=$(sed -n 's/^SYSLOG_PORT=//p' expiry-reminder.conf)
SYSLOG_PORT=${SYSLOG_PORT:-514}

send_reminder() {
    local ts host
    ts=$(LC_ALL=C date '+%b %e %H:%M:%S')
    host=$(hostname)
    if command -v timeout >/dev/null 2>&1; then
        printf '<27>%s %s expiry-reminder: %s\n' "$ts" "$host" "$1" |
            timeout 5 bash -c 'cat > "/dev/tcp/$0/$1"' "$SYSLOG_HOST" "$SYSLOG_PORT"
    else
        printf '<27>%s %s expiry-reminder: %s\n' "$ts" "$host" "$1" > "/dev/tcp/$SYSLOG_HOST/$SYSLOG_PORT"
    fi
}

date_seconds() {
    [[ $1 =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || return 1
    date -u -d "$1" +%s 2>/dev/null
}

today=$(date_seconds "${EXPIRY_TODAY:-$(date +%F)}")
state="expiry-reminder.state"
py=/usr/local/Python3/bin/python3
[[ -x $py ]] || py=python3
exec 9>>expiry-reminder.lock
"$py" -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX)'
tmp=$(mktemp "$state.XXXXXX")
trap 'rm -f "$tmp"' EXIT

while IFS= read -r line || [[ -n $line ]]; do
    [[ $line == \#* || $line != *'|'* ]] && continue
    name=${line%%|*}
    expiry=${line#*|}
    [[ $name =~ [^[:space:]] ]] || continue
    seconds=$(date_seconds "$expiry") || continue
    days=$(( (seconds - today) / 86400 ))

    for threshold in 30 15; do
        key="$line|$threshold"
        grep -Fxq -- "$key" "$tmp" && continue
        if [[ -f $state ]] && grep -Fxq -- "$key" "$state"; then
            printf '%s\n' "$key" >> "$tmp"
        elif (( days >= 0 && days <= threshold && (threshold == 15 || days > 15) )); then
            if send_reminder "$name expires on $expiry ($days days left)."; then
                printf '%s\n' "$key" >> "$state"
                printf '%s\n' "$key" >> "$tmp"
            fi
        fi
    done
done < expiry-items.conf

mv -f "$tmp" "$state"
