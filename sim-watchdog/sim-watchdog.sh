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
SMS_INTERVAL=${SMS_INTERVAL:-600}
PYTHON3=${PYTHON3:-/usr/local/Python3/bin/python3}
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
trap 'rm -f "$cookies" "$state.new" "$pending.new"; rmdir "$lock"' EXIT
umask 077

send() {
    local pri=133 sender timer result=0
    if [[ $1 == err ]]; then pri=131; fi
    {
        printf '<%d>%s %s sim-watchdog: %s\n' "$pri" "$(date '+%b %e %H:%M:%S')" "$(hostname)" "$2" > "/dev/tcp/$SYSLOG_HOST/$SYSLOG_PORT"
    } >/dev/null 2>&1 &
    sender=$!
    { sleep 2; kill "$sender"; } >/dev/null 2>&1 &
    timer=$!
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
    for key in last_tick down_since confirmed handled reboot_at attempts limit_logged login_fail_at up_since up_checks unreachable sms_checked_at sms_python_missing login_rejected_hash login_rejected_at sms_parse_failed; do
        printf '%s=%s\n' "$key" "${!key}"
    done > "$state.new"
    chmod 644 "$state.new"
    mv -f "$state.new" "$state"
}

queue_mail() {
    local msg=$1
    if [[ ! -f $pending ]] || ! grep -Fxq -- "$msg" "$pending"; then
        {
            if [[ -f $pending ]]; then cat "$pending"; fi
            printf '%s\n' "$msg"
        } > "$pending.new"
        mv -f "$pending.new" "$pending"
    fi
}

login() {
    local password encoded response http result
    password=$(cat "$ROUTER_PASSWORD_FILE") || return 1
    encoded=$(printf %s "$password" | base64 | tr -d '\n') || return 1
    : > "$cookies" || return 1
    chmod 600 "$cookies" || return 1
    response=$(printf '{"Input_Account":"%s","Input_Passwd":"%s","currLang":"en","RememberPassword":0,"SHA512_password":false}' "$ROUTER_USER" "$encoded" |
        curl -sk -g --max-time 20 -c "$cookies" -w '\n%{http_code}' -H 'Content-Type: application/json' --data @- "$ROUTER_URL/UserLogin") || return 1
    http=${response##*$'\n'}
    response=${response%$'\n'*}
    session=$(printf '%s\n' "$response" | sed -n '
        s/.*"sessionkey"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p
        t
        s/.*"sessionkey"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p
    ') || return 1
    [[ -z $session ]] || return 0
    result=$(printf '%s\n' "$response" | sed -n 's/.*"result"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p') || return 1
    case $result in
        'Duplicated login'|'Maxium number of login account has reached') return 1 ;;
        'Locked User') return 3 ;;
        ''|ZCFG_SUCCESS) [[ $http == 401 || $http == 403 ]] || return 1 ;;
    esac
    return 2
}

try_login() {
    local fingerprint
    if [[ -n $login_fail_at ]] && (( now - login_fail_at < LOGIN_RETRY_MINUTES * 60 )); then
        return 1
    fi
    fingerprint=$({ sha256sum < "$conf" && sha256sum < "$ROUTER_PASSWORD_FILE"; } | sha256sum) || return 1
    fingerprint=${fingerprint%% *}
    [[ $fingerprint != "$login_rejected_hash" ]] || return 1
    login_fail_at=
    if login; then
        if [[ -n $login_rejected_at ]]; then
            queue_mail "SIM router login working again at $(fmt "$now") (failing since $(fmt "$login_rejected_at"))."
            login_rejected_hash=
            login_rejected_at=
            save_state
        fi
        return 0
    else
        case $? in
            2)
                login_rejected_hash=$fingerprint
                if [[ -z $login_rejected_at ]]; then
                    login_rejected_at=$now
                    queue_mail "SIM router login rejected at $(fmt "$now"), SMS forwarding and automatic reboot stopped until the password file is updated."
                fi
                save_state
                record 'router login rejected' ;;
            3) login_fail_at=$now ;;
            1) if [[ $confirmed == 1 ]]; then say notice 'router login failed, retrying next check'; fi ;;
        esac
        return 1
    fi
}

api() {
    local seconds=$1 path=$2
    shift 2
    curl -sk -g --max-time "$seconds" -b "$cookies" -H "CSRFToken: $session" "$@" "$ROUTER_URL/cgi-bin/$path" </dev/null
}

decode_sms() {
    "$PYTHON3" -c '
import hashlib, json, re, sys

gsm = ("@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞ\x1bÆæßÉ"
       " !\"#¤%&\x27()*+,-./0123456789:;<=>?"
       "¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§"
       "¿abcdefghijklmnopqrstuvwxyzäöñüà")
extensions = {10:"\f", 20:"^", 40:"{", 41:"}", 47:"\\", 60:"[",
              61:"~", 62:"]", 64:"|", 101:"€"}

def sender_name(value):
    codes = iter(bytes.fromhex(value))
    return "".join(extensions[next(codes, None)] if c == 27 else gsm[c]
                   for c in codes)

raw = sys.stdin.buffer.read()
if not raw:
    sys.exit(2)
data = json.loads(raw.decode("utf-8", errors="replace"), strict=False)
if data["result"] != "ZCFG_SUCCESS":
    sys.exit(1)
inbox = data["Object"][0]["SMS_Inbox"]
if not isinstance(inbox, list):
    sys.exit(1)
invalid = False
for sms in inbox:
    if isinstance(sms, dict) and sms.get("State") in (2, 3, "2", "3"):
        continue
    if not isinstance(sms, dict) or not all(isinstance(sms.get(k), str) for k in ("From", "TimeStamp", "Content")):
        invalid = True
        continue
    sender, stamp, body = sms["From"], sms["TimeStamp"], sms["Content"]
    key = hashlib.sha256(json.dumps([sender, stamp, body]).encode()).hexdigest()
    try:
        if int(sms["FromType"]) & 80 == 80:
            sender = sender_name(sender)
    except (KeyError, TypeError, ValueError, IndexError):
        pass
    if sms.get("CharacterSet") in (2, "2"):
        try:
            body = bytes.fromhex(body).decode("utf-16-be")
        except ValueError:
            pass
    when = "20" + stamp[:14].replace("/", "-").replace(",", " ")
    line = "SIM router SMS from " + sender + " at " + when + ": " + body
    line = re.sub(r"[\x00-\x1f\x7f-\x9f\u2028\u2029]", " ", line)
    sys.stdout.buffer.write((key + "\t" + line + "\n").encode("utf-8", errors="replace"))
if invalid:
    sys.exit(1)
' 2>/dev/null
}

check_sms() {
    local messages key line seen=$STATE_DIR/sms-sent
    (( SMS_INTERVAL > 0 )) || return 0
    [[ -n $login_rejected_hash || -n $login_fail_at || -z $sms_checked_at ]] || (( now - sms_checked_at >= SMS_INTERVAL )) || return 0
    sms_checked_at=$now
    if [[ ! -x $PYTHON3 ]]; then
        if [[ $sms_python_missing != 1 ]]; then
            say notice 'python3 unavailable, skipping SIM router SMS'
            sms_python_missing=1
        fi
        return 0
    fi
    sms_python_missing=0
    try_login || return 0
    if messages=$(api 8 'DAL?oid=cellwan_sms' -f | decode_sms); then
        sms_parse_failed=0
    elif [[ $? == 1 && $sms_parse_failed != 1 ]]; then
        say notice 'failed to parse SIM router SMS inbox'
        sms_parse_failed=1
    fi
    api 20 "UserLogout?sessionkey=$session" -X POST >/dev/null || :
    [[ -n $messages ]] || return 0
    save_state
    printf '%s\n' "$messages" | while IFS=$'\t' read -r key line; do
        if [[ -f $seen ]] && grep -Fxq "$key" "$seen"; then continue; fi
        send err "$line" || break
        printf '%s\n' "$key" >> "$seen" || break
    done || :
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
        queue_mail "$msg"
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
    try_login || return 0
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

sms_checked_at=
sms_python_missing=0
login_rejected_hash=
login_rejected_at=
sms_parse_failed=0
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
        if [[ -n $down_since ]]; then recover; fi
        if [[ -z $down_since ]]; then check_sms; fi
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
