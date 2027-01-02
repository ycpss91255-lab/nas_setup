#!/bin/bash
set -e
umask 077
cd "$(dirname "$0")"

SYSLOG_HOST=$(sed -n 's/^SYSLOG_HOST=//p' perm-check.conf)
[[ $SYSLOG_HOST =~ [^[:space:]] ]] || exit 1
SYSLOG_PORT=$(sed -n 's/^SYSLOG_PORT=//p' perm-check.conf)
SYSLOG_PORT=${SYSLOG_PORT:-514}

record() {
    local ts host
    ts=$(LC_ALL=C date '+%b %e %H:%M:%S')
    host=$(hostname)
    if command -v timeout >/dev/null 2>&1; then
        printf '<28>%s %s perm-check: %s\n' "$ts" "$host" "$1" |
            timeout 5 bash -c 'cat > "/dev/tcp/$0/$1"' "$SYSLOG_HOST" "$SYSLOG_PORT"
    else
        printf '<28>%s %s perm-check: %s\n' "$ts" "$host" "$1" > "/dev/tcp/$SYSLOG_HOST/$SYSLOG_PORT"
    fi
}

status=0
number=0
while IFS= read -r line || [[ -n $line ]]; do
    number=$((number + 1))
    [[ $line == \#* || ! $line =~ [^[:space:]] ]] && continue
    IFS='|' read -r name max path <<< "$line"
    if [[ ! $name =~ [^[:space:]] || ! $max =~ ^[0-7]{3,4}$ || $path != /* ]]; then
        message="invalid entry on line $number."
    elif ! mode=$(stat -L -c %a -- "$path" 2>/dev/null); then
        message="cannot check $name."
    elif (( 8#$mode & ~8#$max )); then
        message="$name mode $mode is wider than $max."
    else
        continue
    fi
    record "$message" || status=1
done < perm-items.conf
exit "$status"
