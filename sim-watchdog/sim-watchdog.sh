#!/bin/bash
PATH=${SW_PATH:-/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin}
set -eo pipefail

if [[ ${1-} != run || $# -gt 2 ]]; then
    echo '用法：sim-watchdog.sh run [設定檔]' >&2
    exit 1
fi
conf=${2:-$(dirname "$0")/sim-watchdog.conf}
[[ -r $conf ]] || { echo '無法讀取設定檔' >&2; exit 1; }
. "$conf"
SYSLOG_PORT=${SYSLOG_PORT:-514}
CHECK_INTERVAL=${CHECK_INTERVAL:-15}
CHECKS_PER_RUN=${CHECKS_PER_RUN:-4}
DOWN_SECONDS=${DOWN_SECONDS:-75}
VERIFY_SECONDS=${VERIFY_SECONDS:-300}
MAX_ATTEMPTS_PER_HOUR=${MAX_ATTEMPTS_PER_HOUR:-3}
RECOVER_CHECKS=${RECOVER_CHECKS:-2}
LOGIN_RETRY_MINUTES=${LOGIN_RETRY_MINUTES:-10}
router_host=${ROUTER_URL#*://}
router_host=${router_host%%[/:]*}
SECONDS=0
now=${SW_NOW:-$(date +%s)}
STATE_DIR=${STATE_DIR:-$INSTALL_DIR/state}
state=$STATE_DIR/state
pending=$STATE_DIR/pending-mail
lock=$STATE_DIR/lock
cookies=$STATE_DIR/cookies
mkdir -p "$STATE_DIR"
if ! mkdir "$lock" 2>/dev/null; then
    modified=$(stat -c %Y "$lock") || exit 0
    (( now - modified > 300 )) || exit 0
    rmdir "$lock" && mkdir "$lock" || exit 0
fi
cleanup() {
    rm -f "$cookies" "$state.new" "$pending.new"
    rmdir "$lock"
}
trap cleanup EXIT
umask 077

send() {
    local pri=133 sender timer result=0
    if [[ $1 == err ]]; then pri=131; fi
    trap - EXIT
    {
        printf '<%d>%s %s sim-watchdog: %s\n' "$pri" "$(date '+%b %e %H:%M:%S')" "$(hostname)" "$2" > "/dev/tcp/$SYSLOG_HOST/$SYSLOG_PORT"
    } >/dev/null 2>&1 &
    sender=$!
    { sleep 2; kill "$sender"; } >/dev/null 2>&1 &
    timer=$!
    (( BASH_SUBSHELL )) || trap cleanup EXIT
    wait "$sender" 2>/dev/null || result=$?
    kill "$timer" 2>/dev/null || :
    wait "$timer" 2>/dev/null || :
    return "$result"
}

say() {
    if ! send "$@"; then
        logger -t sim-watchdog -p "local0.$1" -- "$2" || :
    fi
    return 0
}

fmt() {
    date -d "@$1" '+%Y-%m-%d %H:%M:%S'
}

append_event() {
    {
        mkdir -p -m 700 "$OUTAGE_DIR" &&
            printf '%s %s\n' "$(fmt "$now")" "$1" >> "$OUTAGE_DIR/events.log"
    } 2>/dev/null || :
}

record() {
    say notice "$1"
    append_event "$1"
}

empty=
for key in ROUTER_URL ROUTER_USER PING_TARGETS SYSLOG_HOST; do
    if [[ -z ${!key//[[:space:]]/} ]]; then
        empty=${empty:+$empty, }$key
    fi
done
if [[ -n $empty ]]; then
    msg="required settings empty: $empty, not running"
    if [[ -n ${SYSLOG_HOST//[[:space:]]/} ]]; then
        say notice "$msg"
    else
        logger -t sim-watchdog -p local0.notice -- "$msg" || :
    fi
    printf '%s\n' "$msg" >&2
    exit 1
fi

online() {
    local ip
    for ip in $PING_TARGETS; do
        if ping -c 1 -W 3 "$ip" >/dev/null 2>&1; then return 0; fi
    done
    return 1
}

save_state() {
    local key
    for key in last_tick down_since confirmed handled reboot_at attempts limit_logged login_fail_at up_since up_checks unreachable; do
        printf '%s=%s\n' "$key" "${!key}"
    done > "$state.new"
    chmod 644 "$state.new"
    mv -f "$state.new" "$state"
}

login() {
    local password encoded response
    password=$(cat "$ROUTER_PASSWORD_FILE") || return 1
    encoded=$(printf %s "$password" | base64 | tr -d '\n') || return 1
    : > "$cookies" || return 1
    chmod 600 "$cookies" || return 1
    response=$(printf '{"Input_Account":"%s","Input_Passwd":"%s","currLang":"en","RememberPassword":0,"SHA512_password":false}' "$ROUTER_USER" "$encoded" |
        curl -sk -g --max-time 20 -c "$cookies" -H 'Content-Type: application/json' --data @- "$ROUTER_URL/UserLogin") || return 1
    session=$(printf '%s\n' "$response" | sed -n '
        s/.*"sessionkey"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p
        t
        s/.*"sessionkey"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p
    ') || return 1
    [[ -n $session ]] || return 2
}

api() {
    local seconds=$1 path=$2
    shift 2
    curl -sk -g --max-time "$seconds" -b "$cookies" -H "CSRFToken: $session" "$@" "$ROUTER_URL/cgi-bin/$path" </dev/null
}

capture() {
    local first
    if ! api 8 "$1" -f > "$2" || ! IFS= read -r -n 1 first < "$2" || [[ $first == '<' ]]; then
        rm -f "$2"
    fi
}

snapshot() {
    local stamp dir oid log failed=
    local oids="cellwan_status cellwan_band cellwan_wait_state cellwan_mgmt status"
    stamp=$(date -d "@$now" +%Y%m%d-%H%M%S)
    dir=$OUTAGE_DIR/$stamp
    if ! { mkdir -p "$OUTAGE_DIR" && mkdir -m 700 "$dir"; }; then
        say notice "failed to create $dir"
        return 0
    fi
    for oid in $oids; do
        capture "DAL?oid=$oid" "$dir/$oid.json" &
    done
    log='Log?action=GET_LOG&oid=RDM_OID_LOG_CLASSIFY'
    capture "$log&iid=[1,0,0,0,0,0]" "$dir/system-log.json" &
    capture "$log&iid=[2,0,0,0,0,0]" "$dir/security-log.json" &
    wait
    for oid in $oids system-log security-log; do
        if [[ ! -f $dir/$oid.json ]]; then failed="$failed $oid"; fi
    done
    say notice "saved router state to $dir${failed:+, failed:$failed}"
}

clear_event() {
    down_since=
    confirmed=0
    handled=0
    reboot_at=
    limit_logged=0
    login_fail_at=
    up_since=
    up_checks=0
    unreachable=0
}

recover() {
    local msg
    if [[ $confirmed == 1 ]]; then
        if [[ -z $up_since ]]; then up_since=$now; fi
        up_checks=$((up_checks + 1))
        (( up_checks >= RECOVER_CHECKS )) || return 0
        msg="Lab uplink was down from $(fmt "$down_since") to $(fmt "$up_since"), SIM router recovery attempts: $handled."
        if [[ ! -f $pending ]] || ! grep -Fxq -- "$msg" "$pending"; then
            {
                if [[ -f $pending ]]; then cat "$pending"; fi
                printf '%s\n' "$msg"
            } > "$pending.new"
            mv -f "$pending.new" "$pending"
        fi
        append_event "$msg"
        clear_event
        save_state
        return
    elif [[ -n $down_since ]]; then
        say notice "uplink recovered after $((now - down_since)) seconds, no action needed"
    fi
    clear_event
}

outage() {
    local a recent= count=0
    up_since=
    up_checks=0
    if [[ -z $down_since ]]; then
        down_since=$now
        say notice 'uplink down detected'
    fi
    if ! ping -c 1 -W 3 "$router_host" >/dev/null 2>&1; then
        if [[ $unreachable != 1 ]]; then
            record 'SIM router unreachable from NAS, skipping recovery'
            unreachable=1
        fi
        return 0
    fi
    if [[ $unreachable == 1 && $confirmed != 1 ]]; then down_since=$now; fi
    unreachable=0
    (( now - down_since >= DOWN_SECONDS )) || return 0
    if [[ $confirmed != 1 ]]; then
        confirmed=1
        record "uplink down since $(fmt "$down_since"), starting recovery"
    fi
    if [[ -n $reboot_at ]]; then
        (( now - reboot_at >= VERIFY_SECONDS )) || return 0
        record "uplink not recovered $((now - reboot_at)) seconds after router reboot"
        reboot_at=
    fi
    for a in ${attempts//,/ }; do
        if (( now - a < 3600 )); then
            recent=${recent:+$recent,}$a
            count=$((count + 1))
        fi
    done
    attempts=$recent
    if (( count >= MAX_ATTEMPTS_PER_HOUR )); then
        if [[ $limit_logged != 1 ]]; then
            record "reached $MAX_ATTEMPTS_PER_HOUR recovery attempts within the last hour, waiting"
            limit_logged=1
        fi
        return 0
    fi
    if [[ -n $login_fail_at ]] && (( now - login_fail_at < LOGIN_RETRY_MINUTES * 60 )); then
        return 0
    fi
    login || {
        if [[ $? == 2 ]]; then
            login_fail_at=$now
            record 'router login rejected'
        else
            say notice 'router login failed, retrying next check'
        fi
        return 0
    }
    snapshot
    now=${SW_NOW:-$(date +%s)}
    attempts=${attempts:+$attempts,}$now
    handled=$((handled + 1))
    reboot_at=$now
    limit_logged=0
    login_fail_at=
    save_state
    api 15 "Reboot?sessionkey=$session" -X POST --data '' >/dev/null ||
        say notice 'router reboot request failed or timed out, awaiting recovery'
    record "router reboot requested, attempt $handled"
    api 20 "UserLogout?sessionkey=$session" -X POST >/dev/null || :
}

last_tick=
attempts=
clear_event
if [[ -f $state ]]; then . "$state"; fi
for ((i = 0; i < CHECKS_PER_RUN; i++)); do
    check_start=$SECONDS
    now=${SW_NOW:-$(date +%s)}
    if [[ $confirmed != 1 && -n $last_tick ]] && (( now - last_tick > 180 )); then
        down_since=
        login_fail_at=
        say notice 'monitoring gap exceeded 180 seconds, restarting outage timer'
    fi
    last_tick=$now
    if online; then
        recover
        while [[ -s $pending ]]; do
            IFS= read -r msg < "$pending" || [[ -n $msg ]]
            tail -n +2 "$pending" > "$pending.new" || break
            send err "$msg" || break
            mv -f "$pending.new" "$pending"
        done
        if [[ -f $pending && ! -s $pending ]]; then rm -f "$pending"; fi
    else
        outage
    fi
    save_state
    if (( i + 1 >= CHECKS_PER_RUN || SECONDS + CHECK_INTERVAL >= 60 )); then break; fi
    remaining=$((CHECK_INTERVAL - (SECONDS - check_start)))
    if (( remaining > 0 )); then sleep "$remaining"; fi
done
