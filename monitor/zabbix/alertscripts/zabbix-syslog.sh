#!/bin/bash
set -u

host="${1:-}"
port="${2:-514}"
window="${3:-600}"
tz="${4:-+00:00}"
status="${5:-}"
body="${6:-}"
state="${ZABBIX_SYSLOG_STATE:-/tmp/zabbix-syslog}"

case "$(printf %s "$host" | tr '[:upper:]' '[:lower:]')" in
    "" | 127.* | localhost | localhost.* | ::1 | 0:0:0:0:0:0:0:1 | 0.0.0.0 | :: | ::ffff:127.*)
        echo "syslog host must be the NAS LAN address, not '$host'" >&2; exit 1 ;;
esac
[[ "$port" =~ ^[0-9]+$ ]] && [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || { echo "bad syslog port '$port'" >&2; exit 1; }
[[ "$window" =~ ^[0-9]+$ ]] || { echo "bad rate limit '$window'" >&2; exit 1; }
[[ "$tz" =~ ^([+-])([0-9]{2}):([0-9]{2})$ ]] || { echo "bad time zone offset '$tz'" >&2; exit 1; }
offset=$(( (10#${BASH_REMATCH[2]} * 3600 + 10#${BASH_REMATCH[3]} * 60) * (${BASH_REMATCH[1]}1) ))

field() { printf '%s\n' "$body" | sed -n "s/^$1=//p" | head -n 1 | tr -d '\r"' ; }
zhost="$(field host)"
trigger="$(field trigger)"
severity="$(field severity)"
event="$(field event)"
triggerid="$(field trigger_id)"
[[ "$event" =~ ^[0-9]+$ ]] && [[ "$triggerid" =~ ^[0-9]+$ ]] || { echo "message has no event / trigger_id" >&2; exit 1; }

mkdir -p "$state"
now="$(date +%s)"
case "$status" in
    PROBLEM)
        last="$(cat "$state/trigger-$triggerid" 2>/dev/null || echo 0)"
        if [ $((now - last)) -lt "$window" ]; then
            echo "suppressed event $event: trigger $triggerid already sent $((now - last))s ago" >&2
            exit 0
        fi ;;
    RECOVERY)
        if [ ! -e "$state/event-$event" ]; then
            echo "suppressed recovery of event $event: its problem was not sent" >&2
            exit 0
        fi ;;
    *) echo "unknown status '$status'" >&2; exit 1 ;;
esac

if [[ "$trigger" == "Host down:"* ]]; then
    if [ "$status" = PROBLEM ]; then
        kind=host-down
        stamp="$(field since)"
    else
        kind=host-up
        stamp="$(field recovered)"
    fi
    [[ "$stamp" =~ ^[0-9]+$ ]] || stamp="$now"
    since="$(date -u -d "@$((10#$stamp + offset))" '+%Y-%m-%dT%H:%M:%S')$tz"
    message="$kind host=$zhost since=$since"
else
    message="$status host=\"$zhost\" trigger=\"$trigger\" severity=$severity event=$event"
fi
line="<27>$(date -u -d "@$((now + offset))" '+%b %e %H:%M:%S') zabbix zabbix-alert: $message"
timeout 10 bash -c 'printf "%s\n" "$1" > "/dev/tcp/$2/$3"' _ "$line" "$host" "$port" || { echo "cannot send to $host:$port" >&2; exit 1; }

if [ "$status" = PROBLEM ]; then
    echo "$now" > "$state/trigger-$triggerid"
    : > "$state/event-$event"
else
    rm -f "$state/event-$event"
fi
find "$state" -type f -mmin +10080 -delete 2>/dev/null || true
