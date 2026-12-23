#!/bin/sh
host="$1" port="$2" limit="$3" window="$4" max="$5" kind="$6" name="$7" client="$8" cli="$9"
state="${WIFI_LOG_STATE:-/run/wifi-radius}"
now="${WIFI_LOG_NOW:-$(date +%s)}"

send() { timeout 5 logger --rfc3164 --tcp --server "$host" --port "$port" --tag wifi-radius --priority "$1" -- "$2"; }
skipped() { send authpriv.notice "login failure counter skipped: [$name] (client $client cli $cli)"; exit 0; }

if [ "$kind" = ok ]; then
    send authpriv.info "Login OK: [$name] (client $client cli $cli)"
else
    send authpriv.notice "Login incorrect: [$name] (client $client cli $cli)"
fi

case "$kind" in
    ok | fail | unknown) ;;
    *) exit 0 ;;
esac
mkdir -p "$state" 2>/dev/null && [ -d "$state" ] && [ -w "$state" ] || skipped
exec 9>>"$state/lock" || skipped
flock -w 2 9 || skipped

find "$state" -maxdepth 1 -name '[adg]-*' -mmin +"$window" -delete 2>/dev/null

key() { printf %s "$1" | sha256sum | cut -c1-64; }

load() {
    count=0 first="$now" alerted=0
    [ -f "$1" ] && read -r count first alerted < "$1"
    case "$count:$first:$alerted" in
        *[!0-9:]* | :* | *::* | *:) count=0 first="$now" alerted=0 ;;
    esac
    [ $((now - first)) -lt $((window * 60)) ] || { count=0 first="$now" alerted=0; }
}

bump() {
    load "$1"
    count=$((count + 1))
    fire=0
    if [ "$count" -gt "$limit" ] && [ "$alerted" = 0 ]; then
        fire=1 alerted=1
    fi
    printf '%s %s %s\n' "$count" "$first" "$alerted" > "$1" || fire=0
}

alerts=
queue() {
    load "$state/g-alerts"
    sent_count="$count" gfirst="$first"
    if [ "$sent_count" -lt "$max" ]; then
        alerts="$alerts$1
"
    elif [ "$sent_count" -eq "$max" ]; then
        until="$(date -d "@$((gfirst + window * 60))" +%H:%M 2>/dev/null || echo "$((window))m")"
        alerts="${alerts}further alerts suppressed until $until (limit $max per ${window}m)
"
    fi
    [ "$sent_count" -gt "$max" ] || printf '%s %s 0\n' "$((sent_count + 1))" "$gfirst" > "$state/g-alerts" || true
}

account="$state/a-$(key "$name")"
device="$state/d-$(key "$cli")"
if [ "$kind" = ok ]; then
    rm -f "$account"
else
    if [ "$kind" = fail ] && [ "$name" != '<invalid>' ]; then
        bump "$account"
        [ "$fire" = 0 ] || queue "repeated login failures: [$name] count=$count within ${window}m (client $client cli $cli)"
    fi
    case "$cli" in
        '' | '<invalid>') ;;
        *)
            bump "$device"
            [ "$fire" = 0 ] || queue "repeated login failures from device: cli $cli count=$count within ${window}m (client $client last [$name])"
            ;;
    esac
fi
flock -u 9

printf %s "$alerts" | while IFS= read -r line; do
    send authpriv.err "$line"
done
exit 0
