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
now=${SW_NOW:-$(date +%s)}
STATE_DIR=${STATE_DIR:-$INSTALL_DIR/state}
state=$STATE_DIR/state
lock=$STATE_DIR/lock
cookies=$STATE_DIR/cookies
mkdir -p "$STATE_DIR"
if ! mkdir "$lock" 2>/dev/null; then
    modified=$(stat -c %Y "$lock") || exit 0
    (( now - modified > 600 )) || exit 0
    rmdir "$lock" && mkdir "$lock" || exit 0
fi
trap 'rm -f "$cookies" "$state.new"; rmdir "$lock"' EXIT
umask 077

say() {
    local pri=133
    if [[ $1 == err ]]; then pri=131; fi
    if [[ -n $SYSLOG_HOST ]] && {
        printf '<%d>%s %s sim-watchdog: %s\n' "$pri" "$(date '+%b %e %H:%M:%S')" "$(hostname)" "$2" > "/dev/tcp/$SYSLOG_HOST/$SYSLOG_PORT"
    } 2>/dev/null; then
        return 0
    fi
    logger -t sim-watchdog -p "local0.$1" -- "$2" || :
}

online() {
    local ip answer
    for ip in $PING_TARGETS; do
        if ping -c 1 -W 3 "$ip" >/dev/null 2>&1; then return 0; fi
    done
    answer=$(dig "@$DNS_SERVER" +time=3 +tries=1 +short A "$DNS_NAME") || return 1
    awk -F '[.]' '/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $1<=255 && $2<=255 && $3<=255 && $4<=255 { ok=1 } END { exit !ok }' <<< "$answer"
}

save_state() {
    local key
    for key in last_tick down_since last_reboot reboot_at locked alerted rebooted login_fail_at; do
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
    [[ -n $session ]]
}

api() {
    local seconds=$1 path=$2
    shift 2
    curl -sk -g --max-time "$seconds" -b "$cookies" -H "CSRFToken: $session" "$@" "$ROUTER_URL/cgi-bin/$path" </dev/null
}

snapshot() {
    local stamp dir oid log
    stamp=$(date -d "@$now" +%Y%m%d-%H%M%S)
    dir=$OUTAGE_DIR/$stamp
    if ! { mkdir -p "$OUTAGE_DIR" && mkdir -m 700 "$dir"; }; then
        say notice "failed to create $dir"
        return 0
    fi
    for oid in cellwan_status cellwan_band cellwan_wait_state cellwan_mgmt status; do
        api 20 "DAL?oid=$oid" > "$dir/$oid.json" || say notice "failed to save $oid"
    done
    log='Log?action=GET_LOG&oid=RDM_OID_LOG_CLASSIFY'
    api 20 "$log&iid=[1,0,0,0,0,0]" > "$dir/system-log.json" || say notice 'failed to save system log'
    api 20 "$log&iid=[2,0,0,0,0,0]" > "$dir/security-log.json" || say notice 'failed to save security log'
    say notice "saved router state to $dir"
}

recover() {
    local dur
    if [[ -n $down_since ]]; then
        dur=$(( (now - down_since) / 60 ))
        if [[ $rebooted == 1 ]]; then
            say err "Lab uplink was down for $dur min, SIM router was rebooted and the uplink has recovered."
        elif [[ $alerted == 1 ]]; then
            say err "Lab uplink was down for $dur min and has recovered without a router reboot."
        else
            say notice "uplink recovered after $dur min, no reboot needed"
        fi
    fi
    down_since=
    reboot_at=
    locked=0
    alerted=0
    rebooted=0
    login_fail_at=
}

outage() {
    local dur
    if [[ -z $down_since ]]; then
        down_since=$now
        say notice 'uplink down detected'
    fi
    dur=$(( (now - down_since) / 60 ))
    if [[ -n $reboot_at ]]; then
        if (( now - reboot_at >= VERIFY_MINUTES * 60 )); then
            say err "Lab uplink has been down for $dur min, SIM router was rebooted but the uplink has not recovered; automatic reboot stopped."
            locked=1
            alerted=1
            reboot_at=
        else
            say notice 'waiting for uplink recovery after reboot'
        fi
    elif [[ $locked == 1 ]] || (( dur < DOWN_MINUTES )); then
        return 0
    elif [[ -n $last_reboot ]] && (( now - last_reboot < REBOOT_INTERVAL_MINUTES * 60 )); then
        if [[ $alerted != 1 ]]; then
            say err "Lab uplink has been down for $dur min, SIM router was not rebooted because it was already rebooted within the last $REBOOT_INTERVAL_MINUTES min."
            alerted=1
        fi
    elif [[ -n $login_fail_at ]] && (( now - login_fail_at < LOGIN_RETRY_MINUTES * 60 )); then
        return 0
    elif ! login; then
        login_fail_at=$now
        say notice 'router login failed'
        if [[ $alerted != 1 ]]; then
            say err "Lab uplink has been down for $dur min, SIM router login failed so it was not rebooted."
            alerted=1
        fi
    else
        snapshot
        last_reboot=$now
        reboot_at=$now
        rebooted=1
        save_state
        if api 15 "Reboot?sessionkey=$session" -X POST --data '' >/dev/null; then
            say notice 'router reboot requested'
        else
            say notice 'router reboot request failed or timed out, awaiting recovery'
        fi
        api 20 "UserLogout?sessionkey=$session" -X POST >/dev/null || :
    fi
}

last_tick=
last_reboot=
down_since=
reboot_at=
locked=0
alerted=0
rebooted=0
login_fail_at=
if [[ -f $state ]]; then . "$state"; fi
if [[ -n $last_tick ]] && (( now - last_tick > 180 )); then
    down_since=
    login_fail_at=
    say notice 'monitoring gap exceeded 180 seconds, restarting outage timer'
fi
last_tick=$now
if online; then recover; else outage; fi
save_state
