#!/bin/sh
host="$1" port="$2" limit="$3" window="$4" max="$5" kind="$6" name="$7" client="$8" cli="$9"
state="${WIFI_LOG_STATE:-/run/wifi-radius}"
now="${WIFI_LOG_NOW:-$(date +%s)}"
device_cap=1500

send() { timeout 5 logger --rfc3164 --tcp --server "$host" --port "$port" --tag wifi-radius --priority "$1" -- "$2"; }
skipped() { send authpriv.notice "login failure counter skipped: [$name] (client $client cli $cli)"; exit 0; }

case "$kind" in
    macdeny) send authpriv.notice "Login rejected, device not in Wi-Fi allowlist: [$name] (client $client cli $cli)"; exit 0 ;;
    macreport) send authpriv.notice "Device not in Wi-Fi allowlist (report only, allowed): [$name] (client $client cli $cli)"; exit 0 ;;
esac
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

find "$state" -maxdepth 1 -name '[ad]-*' -mmin +"$window" -delete 2>/dev/null
devices="$(find "$state" -maxdepth 1 -name 'd-*' | wc -l)"
if [ "$devices" -ge "$device_cap" ]; then
    ls -1tr "$state" | grep '^d-' | head -n "$((devices - device_cap + 1))" | sed "s|^|$state/|" | xargs rm -f
fi

key() { printf %s "$1" | sha256sum | cut -c1-64; }

load() {
    count=0 first="$now" extra=0
    [ -f "$1" ] && read -r count first extra < "$1"
    case "$count:$first:$extra" in
        *[!0-9:]* | :* | *::* | *:) count=0 first="$now" extra=0 ;;
    esac
    expired=0
    [ $((now - first)) -lt $((window * 60)) ] || { expired=1; }
}

full=0
alerts=
add_alert() {
    alerts="$alerts$1
"
}

bump() {
    load "$1"
    [ "$expired" = 0 ] || { count=0 first="$now" extra=0; }
    count=$((count + 1))
    fire=0
    if [ "$count" -gt "$limit" ] && [ "$extra" = 0 ]; then
        fire=1 extra=1
    fi
    printf '%s %s %s\n' "$count" "$first" "$extra" 2>/dev/null > "$1" || { fire=0 full=1; }
}

category() {
    case "$1" in
        account) printf account ;;
        device) printf device ;;
    esac
}

flush() {
    load "$state/g-$1"
    if [ "$expired" = 1 ] && [ -f "$state/g-$1" ]; then
        if [ "$extra" -gt 0 ]; then
            names=
            [ ! -f "$state/g-$1-names" ] || names="$(tr '\n' ' ' < "$state/g-$1-names" | cut -c1-300)"
            add_alert "Wi-Fi alert summary: $extra $(category "$1") alerts suppressed in the last $window min: ${names% }"
        fi
        rm -f "$state/g-$1" "$state/g-$1-names"
    fi
}

budget() {
    load "$state/g-$1"
    [ "$expired" = 0 ] || { count=0 first="$now" extra=0; }
    if [ "$count" -lt "$max" ]; then
        add_alert "$2"
        count=$((count + 1))
    else
        if [ "$extra" = 0 ]; then
            add_alert "Wi-Fi alerts paused: further $(category "$1") alerts suppressed until $(date -d "@$((first + window * 60))" +%H:%M 2>/dev/null) (limit $max per $window min)."
        fi
        extra=$((extra + 1))
        if [ -n "$3" ] && [ "$(wc -l < "$state/g-$1-names" 2>/dev/null || echo 0)" -lt 5 ]; then
            printf '[%s]\n' "$(printf %s "$3" | cut -c1-64)" >> "$state/g-$1-names" 2>/dev/null || full=1
        fi
    fi
    printf '%s %s %s\n' "$count" "$first" "$extra" 2>/dev/null > "$state/g-$1" || full=1
}

flush account
flush device

shown() { case "$1" in '' | '<invalid>') printf unknown ;; *) printf %s "$1" ;; esac; }

account="$state/a-$(key "$name")"
device="$state/d-$(key "$cli")"
if [ "$kind" = ok ]; then
    rm -f "$account"
else
    if [ "$kind" = fail ] && [ "$name" != '<invalid>' ]; then
        bump "$account"
        [ "$fire" = 0 ] || budget account "Wi-Fi login failures: account $name failed $count times in $window min (AP $client, device $(shown "$cli"))." "$name"
    fi
    case "$cli" in
        '' | '<invalid>') ;;
        *)
            bump "$device"
            [ "$fire" = 0 ] || budget device "Wi-Fi login failures: device $cli failed $count times in $window min, last account $(shown "$name") (AP $client)." "$cli"
            ;;
    esac
fi
flock -u 9

[ "$full" = 0 ] || send authpriv.notice "login failure counter storage full: [$name] (client $client cli $cli)"
printf %s "$alerts" | while IFS= read -r line; do
    [ -z "$line" ] || send authpriv.err "$line"
done
exit 0
