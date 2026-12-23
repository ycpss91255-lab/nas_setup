#!/bin/sh
host="$1" port="$2" limit="$3" window="$4" kind="$5" name="$6" client="$7" cli="$8"
state="${WIFI_LOG_STATE:-/run/wifi-radius}"
now="${WIFI_LOG_NOW:-$(date +%s)}"

send() { timeout 5 logger --rfc3164 --tcp --server "$host" --port "$port" --tag wifi-radius --priority "$1" -- "$2"; }

if [ "$kind" = ok ]; then
    send authpriv.info "Login OK: [$name] (client $client cli $cli)"
else
    send authpriv.notice "Login incorrect: [$name] (client $client cli $cli)"
fi

[ "$kind" = ok ] || [ "$kind" = fail ] || exit 0
mkdir -p "$state" 2>/dev/null && [ -d "$state" ] && [ -w "$state" ] || exit 0
exec 9>>"$state/lock" || exit 0
flock -w 2 9 || exit 0

key() { printf %s "$1" | od -An -tx1 | tr -d ' \n'; }

bump() {
    count=0 first="$now" alerted=0
    [ -f "$1" ] && read -r count first alerted < "$1"
    case "$count:$first:$alerted" in
        *[!0-9:]* | :* | *::* | *:) count=0 first="$now" alerted=0 ;;
    esac
    [ $((now - first)) -lt $((window * 60)) ] || { count=0 first="$now" alerted=0; }
    count=$((count + 1))
    fire=0
    if [ "$count" -gt "$limit" ] && [ "$alerted" = 0 ]; then
        fire=1 alerted=1
    fi
    printf '%s %s %s\n' "$count" "$first" "$alerted" > "$1" || fire=0
}

account="$state/a-$(key "$name")"
device="$state/d-$(key "$cli")"
alert_account= alert_device=
if [ "$kind" = ok ]; then
    rm -f "$account"
else
    bump "$account"
    [ "$fire" = 0 ] || alert_account="repeated login failures: [$name] count=$count within ${window}m (client $client cli $cli)"
    case "$cli" in
        '' | '<invalid>') ;;
        *)
            bump "$device"
            [ "$fire" = 0 ] || alert_device="repeated login failures from device: cli $cli count=$count within ${window}m (client $client last [$name])"
            ;;
    esac
fi
flock -u 9

[ -z "$alert_account" ] || send authpriv.err "$alert_account"
[ -z "$alert_device" ] || send authpriv.err "$alert_device"
exit 0
