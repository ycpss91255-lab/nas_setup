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

marker=expiry-reminder.empty
now="${EXPIRY_TODAY:-$(date +%F)} $(date +%H:%M)"
valid=0

send_recovery() {
    local since back
    since=$(sed -n 1p "$marker")
    back=$(sed -n 's/^back //p' "$marker")
    if [[ -z $back ]]; then
        back=$now
        printf 'back %s\n' "$back" >> "$marker"
    fi
    if send_reminder "Expiry reminder: the item list is back (missing or empty since $since, recovered $back)."; then
        rm -f "$marker"
    fi
}

if [[ -e $marker && -n $(sed -n '/^back /p' "$marker") ]]; then
    send_recovery
fi
if [[ ! -f expiry-items.conf ]] || ! exec 8< expiry-items.conf; then
    exec 8< /dev/null
fi
while IFS= read -r line || [[ -n $line ]]; do
    [[ $line == \#* || $line != *'|'* ]] && continue
    name=${line%%|*}
    expiry=${line#*|}
    [[ $name =~ [^[:space:]] ]] || continue
    seconds=$(date_seconds "$expiry") || continue
    if (( ! valid )); then
        valid=1
        [[ ! -e $marker ]] || send_recovery
    fi
    days=$(( (seconds - today) / 86400 ))

    for threshold in 30 15; do
        key="$line|$threshold"
        rc=1
        if [[ -f $state ]]; then
            rc=0
            grep -Fxq -- "$key" "$state" || rc=$?
        fi
        (( rc == 0 )) && continue
        (( rc == 1 )) || exit 1
        if (( days >= 0 && days <= threshold && (threshold == 15 || days > 15) )); then
            printf '\n#%s\n' "$key" >> "$state" || exit 1
            if send_reminder "$name expires on $expiry ($days days left)."; then
                "$py" - "$state" "$key" <<'PY' || exit 1
import os
import sys

state, key = sys.argv[1:]
with open(state, "r+b") as f:
    pos = f.seek(-(len(os.fsencode(key)) + 2), os.SEEK_END)
    if f.read(1) != b"#":
        sys.exit(1)
    f.seek(pos)
    if f.write(b"\n") != 1:
        sys.exit(1)
PY
            fi
        fi
    done
done <&8

if [[ $valid == 0 ]]; then
    [[ -e $marker ]] || printf '%s\n' "$now" > "$marker"
    sed -i '/^back /d' "$marker"
    if [[ -z $(sed -n '/^sent$/p' "$marker") ]] &&
        send_reminder 'Expiry reminder: the item list is missing or empty.'; then
        echo sent >> "$marker"
    fi
fi
