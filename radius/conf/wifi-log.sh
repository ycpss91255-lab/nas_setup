#!/bin/sh
host="$1" port="$2" limit="$3" window="$4" max="$5" kind="$6" name="$7" client="$8" cli="$9"
state="${WIFI_LOG_STATE:-/run/wifi-radius}"
now="${WIFI_LOG_NOW:-$(date +%s)}"
device_cap=1500
account_cap=256
event_cap=128
link_cap=60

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
(exec 9>>"$state/lock") 2>/dev/null || skipped
exec 9>>"$state/lock"
flock -w 2 9 || skipped

find "$state" -maxdepth 1 -name '[ad]-*' -mmin +"$window" -delete 2>/dev/null
rm -f "$state/g-account-names" "$state/g-device-names"

trim() {
    files="$(find "$state" -maxdepth 1 -type f -name "$1-*" | wc -l)"
    if [ "$files" -ge "$2" ]; then
        (cd "$state" && ls -1tr | grep "^$1-" | head -n "$((files - $2 + 1))" | xargs rm -f)
    fi
}

key() { printf %s "$1" | sha256sum | cut -c1-64; }

load() {
    count=0 first="$now" extra=0 previous=
    [ -f "$1" ] && read -r count first extra previous < "$1"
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
    load "$state/$1"
    [ "$expired" = 0 ] || { count=0 first="$now" extra=0; }
    count=$((count + 1))
    [ -f "$state/$1" ] || trim "${1%%-*}" "$2"
    printf '%s %s 0 %s\n' "$count" "$first" "$3" 2>/dev/null > "$state/$1" || { count=0 full=1; }
}

shown() { case "$1" in '' | '<invalid>') printf unknown ;; *) printf %s "$1" ;; esac; }
stamp() { date -d "@$1" '+%Y-%m-%d %H:%M'; }

save_event() {
    printf '%s %s %s %s\n' "$since" "$now" "$silent" "$links" 2>/dev/null > "$state/event.tmp" &&
        mv -f "$state/event.tmp" "$1" || { full=1; return 1; }
}

open_event() {
    if [ "$events" -ge "$event_cap" ]; then
        full=1
        return
    fi
    load "$state/g-$1"
    [ "$expired" = 0 ] || { count=0 first="$now" extra=0; }
    silent=0
    [ "$count" -lt "$max" ] || silent=1
    save_event "$state/e-$2" || return
    if [ "$silent" = 0 ]; then
        add_alert "$3"
        count=$((count + 1))
    else
        notice="$3"
        if [ "$extra" = 0 ]; then
            add_alert "Wi-Fi alerts paused: further $1 alerts suppressed until $(date -d "@$((first + window * 60))" +%H:%M 2>/dev/null) (limit $max per $window min)."
        fi
        extra=1
    fi
    printf '%s %s %s\n' "$count" "$first" "$extra" 2>/dev/null > "$state/g-$1" || full=1
}

linked() {
    [ -n "$1" ] || return 1
    case " $links " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

close_event() {
    set -- "$event"
    for id in $links; do set -- "$@" "$state/$id"; done
    rm -f "$@"
}

extend_event() {
    read -r since last silent links < "$1" || return
    event="$1"
    if [ -n "$2" ]; then
        addition="$2"
        set -- $links
        if [ "$#" -lt "$link_cap" ]; then
            links="$links $addition"
        else
            full=1
        fi
    fi
    save_event "$event"
}

notice= account= device=
identity="a-$(key "$name")"
case "$name" in
    '<invalid>') ;;
    *) [ "$kind" = unknown ] || account="$identity" ;;
esac
case "$cli" in
    '' | '<invalid>') ;;
    *) device="d-$(key "$cli")" ;;
esac

events=0 account_event= device_event=
for event in "$state"/e-*; do
    [ -f "$event" ] || continue
    read -r since last silent links < "$event" || continue
    if [ $((now - last)) -ge 86400 ]; then
        close_event
        continue
    fi
    events=$((events + 1))
    linked "$account" && account_event="$event"
    linked "$device" && device_event="$event"
    if [ "$kind" = ok ]; then
        case " $links " in
            *" d-"*) [ "$device_event" = "$event" ] || continue ;;
            *) [ "$account_event" = "$event" ] || continue ;;
        esac
        close_event
        [ "$silent" = 1 ] || add_alert "Wi-Fi login recovered at $(stamp "$now"): account $(shown "$name") on device $(shown "$cli") (failing since $(stamp "$since"))."
    fi
done

if [ "$kind" = ok ]; then
    [ -z "$account" ] || rm -f "$state/$account"
    if [ -n "$device" ] && [ -f "$state/$device" ]; then
        load "$state/$device"
        [ "$previous" != "$identity" ] || rm -f "$state/$device"
    fi
else
    account_count=0 device_count=0
    trim d "$device_cap"
    if [ -n "$account" ]; then
        bump "$account" "$account_cap" ""
        account_count="$count" account_first="$first"
    fi
    if [ -n "$device" ]; then
        bump "$device" "$device_cap" "$identity"
        device_count="$count" device_first="$first"
    fi
    if [ -n "$account_event$device_event" ]; then
        addition=
        if [ "$account_count" -gt "$limit" ] && [ -z "$account_event" ]; then
            addition="$account"
        elif [ "$device_count" -gt "$limit" ] && [ -z "$device_event" ]; then
            addition="$device"
        fi
        extend_event "${account_event:-$device_event}" "$addition"
        if [ -n "$account_event" ] && [ -n "$device_event" ] && [ "$account_event" != "$device_event" ]; then
            extend_event "$device_event" ""
        fi
    elif [ "$account_count" -gt "$limit" ] && [ "$device_count" -gt "$limit" ]; then
        links="$account $device" since="$account_first"
        [ "$device_first" -ge "$since" ] || since="$device_first"
        open_event account "$account" "Wi-Fi login failures: account $name on device $cli failed $account_count times in $window min (AP $client)."
    elif [ "$account_count" -gt "$limit" ]; then
        links="$account" since="$account_first"
        open_event account "$account" "Wi-Fi login failures: account $name failed $account_count times in $window min (AP $client, device $(shown "$cli"))."
    elif [ "$device_count" -gt "$limit" ]; then
        links="$device" since="$device_first"
        open_event device "$device" "Wi-Fi login failures: device $cli failed $device_count times in $window min, last account $(shown "$name") (AP $client)."
    fi
fi
flock -u 9

[ -z "$notice" ] || send authpriv.notice "$notice"
[ "$full" = 0 ] || send authpriv.notice "login failure counter storage full: [$name] (client $client cli $cli)"
printf %s "$alerts" | while IFS= read -r line; do
    [ -z "$line" ] || send authpriv.err "$line"
done
exit 0
