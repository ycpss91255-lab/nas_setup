#!/bin/bash
set -u

[ $# -eq 6 ] && set -- "$1" "$2" "${@:4}"
host="${1:-}"
port="${2:-514}"
tz="${3:-+00:00}"
status="${4:-}"
body="${5:-}"
state="${ZABBIX_SYSLOG_STATE:-/tmp/zabbix-syslog}"

case "$(printf %s "$host" | tr '[:upper:]' '[:lower:]')" in
    "" | 127.* | localhost | localhost.* | ::1 | 0:0:0:0:0:0:0:1 | 0.0.0.0 | :: | ::ffff:127.*)
        echo "syslog host must be the NAS LAN address, not '$host'" >&2; exit 1 ;;
esac
[[ "$port" =~ ^[0-9]+$ ]] && [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || { echo "bad syslog port '$port'" >&2; exit 1; }
[[ "$tz" =~ ^([+-])([0-9]{2}):([0-9]{2})$ ]] || { echo "bad time zone offset '$tz'" >&2; exit 1; }
offset=$(( (10#${BASH_REMATCH[2]} * 3600 + 10#${BASH_REMATCH[3]} * 60) * (${BASH_REMATCH[1]}1) ))

field() { printf '%s\n' "$body" | sed -n "s/^$1=//p" | head -n 1 | tr -d '\r"' ; }
zhost="$(field host)"
trigger="$(field trigger)"
event="$(field event)"
triggerid="$(field trigger_id)"
[[ "$event" =~ ^[0-9]+$ ]] && [[ "$triggerid" =~ ^[0-9]+$ ]] || { echo "message has no event / trigger_id" >&2; exit 1; }

mkdir -p "$state"
now="$(date +%s)"
case "$status" in
    PROBLEM)
        if [ -e "$state/event-$event" ]; then
            echo "suppressed event $event: problem already sent" >&2
            exit 0
        fi ;;
    RECOVERY)
        if [ ! -e "$state/event-$event" ]; then
            echo "suppressed recovery of event $event: its problem was not sent" >&2
            exit 0
        fi ;;
    *) echo "unknown status '$status'" >&2; exit 1 ;;
esac

if [ "$status" = PROBLEM ]; then
    stamp="$(field since)"
else
    stamp="$(field recovered)"
fi
host_down="Host down: no response for 3 checks"
delay=0
if ! [[ "$stamp" =~ ^[0-9]+$ ]]; then
    stamp="$now"
elif [[ "$status" == PROBLEM && "$trigger" == "$host_down" ]]; then
    delay=120
fi
time="$(date -u -d "@$((10#$stamp - delay + offset))" '+%H:%M')"
start=""
since="$(field since)"
if [ "$status" = RECOVERY ] && [[ "$since" =~ ^[0-9]+$ ]]; then
    [[ "$trigger" == "$host_down" ]] && delay=120
    start="$(date -u -d "@$((10#$since - delay + offset))" '+%Y-%m-%d %H:%M')"
fi

case "$trigger" in
    "$host_down")
        problem="Host down: $zhost has not responded since about $time (3 checks, 3 min)."
        recovery="Host up: $zhost responding again since $time." ;;
    *"Lab uplink down"*)
        problem="Lab uplink down: $zhost cannot reach the internet since $time."
        recovery="Lab uplink up: $zhost reaching the internet again since $time." ;;
    "Lab DNS: no answer")
        problem="Lab DNS down: no answer since $time."
        recovery="Lab DNS up: answering again since $time." ;;
    "Lab DNS: wrong answer")
        problem="Lab DNS wrong answer: incorrect records since $time."
        recovery="Lab DNS fixed: correct answers again since $time." ;;
    "Lab DNS: checker agent unavailable")
        problem="DNS checker offline: cannot check Lab DNS since $time."
        recovery="DNS checker online: checking Lab DNS again since $time." ;;
    *)
        if [[ "$trigger" =~ ^Linux:\ FS\ \[(.+)\]:\ Space\ is\ critically\ low\ \(used\ \>\ ([0-9.]+)% ]]; then
            problem="Disk almost full: $zhost ${BASH_REMATCH[1]} is over ${BASH_REMATCH[2]}% used since $time."
            recovery="Disk space recovered: $zhost ${BASH_REMATCH[1]} has enough free space since $time."
        elif [[ "$trigger" =~ ^Lab\ certificates:\ (.+:[0-9]+)\ has\ no\ data$ ]]; then
            problem="Certificate check failed: no data for ${BASH_REMATCH[1]} since $time."
            recovery="Certificate check recovered: data for ${BASH_REMATCH[1]} again since $time."
        elif [[ "$trigger" =~ ^Lab\ certificates:\ (.+:[0-9]+)\ expires\ in\ less\ than\ ([0-9]+)\ days$ ]]; then
            problem="Certificate expiring: ${BASH_REMATCH[1]} expires in less than ${BASH_REMATCH[2]} days (seen $time)."
            recovery="Certificate renewed: ${BASH_REMATCH[1]} no longer expiring soon ($time)."
        elif [[ "$trigger" =~ ^Lab\ certificates:\ (.+:[0-9]+)\ not\ valid\ for\ the\ lab\ CA$ ]]; then
            problem="Certificate invalid: ${BASH_REMATCH[1]} is not signed by the lab CA or has expired since $time."
            recovery="Certificate valid: ${BASH_REMATCH[1]} is valid again since $time."
        elif [[ "$trigger" =~ ^Lab\ certificates:\ CA\ expires\ in\ less\ than\ ([0-9]+)\ days$ ]]; then
            problem="Lab CA expiring: expires in less than ${BASH_REMATCH[1]} days (seen $time)."
            recovery="Lab CA renewed: no longer expiring soon ($time)."
        else
            problem="Monitoring alert: $zhost has an unclassified problem (event $event), see the monitoring web page."
            recovery="Monitoring recovered: $zhost problem (event $event) resolved at $time."
        fi ;;
esac
message="$problem"
if [ "$status" = RECOVERY ]; then
    message="$recovery"
    [ -n "$start" ] && message="${message%.} (problem since $start)."
fi
line="<27>$(date -u -d "@$((now + offset))" '+%b %e %H:%M:%S') zabbix zabbix-alert: $message"
timeout 10 bash -c 'printf "%s\n" "$1" > "/dev/tcp/$2/$3"' _ "$line" "$host" "$port" || { echo "cannot send to $host:$port" >&2; exit 1; }

if [ "$status" = PROBLEM ]; then
    : > "$state/event-$event"
else
    rm -f "$state/event-$event"
fi
