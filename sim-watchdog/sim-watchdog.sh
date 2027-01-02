#!/bin/bash
PATH=${SW_PATH:-/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin}
set -eo pipefail

if [[ ( ${1-} != run && ${1-} != login-test ) || $# -gt 2 ]]; then
    echo '用法：sim-watchdog.sh {run|login-test} [設定檔]' >&2
    exit 1
fi
conf=${2:-$(dirname "$0")/sim-watchdog.conf}
[[ -r $conf ]] || { echo '無法讀取設定檔' >&2; exit 1; }
conf_hash=$(sha256sum < "$conf")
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

online() {
    local ip
    for ip in $PING_TARGETS; do
        if ping -c 1 -W 3 "$ip" >/dev/null 2>&1; then return 0; fi
    done
    return 1
}

write_state() {
    local key
    for key in last_tick down_since confirmed handled reboot_at attempts limit_logged login_fail_at login_fail_count login_hash up_since up_checks unreachable lost_since sms_checked_at sms_python_missing login_rejected_hash login_rejected_at login_mail sms_parse_failed; do
        printf '%s=%s\n' "$key" "${!key}" || return 1
    done
}

save_state() {
    write_state > "$state.new" &&
        chmod 644 "$state.new" &&
        mv -f "$state.new" "$state" && return 0
    rm -f "$state.new"
    return 1
}

queue_mail() {
    local msg=$1
    if [[ -f $pending ]]; then
        grep -Fxq -- "$msg" "$pending" && return 0
        [[ $? == 1 ]] || return 1
    fi
    {
        { [[ ! -f $pending ]] || cat "$pending"; } &&
            printf '%s\n' "$msg"
    } > "$pending.new" && mv -f "$pending.new" "$pending" && return 0
    rm -f "$pending.new"
    return 1
}

queue_login_mail() {
    local entry since restored msg
    for entry in ${login_mail//,/ }; do
        since=$(fmt "${entry%%:*}")
        if [[ $entry == *:* ]]; then
            restored=$(fmt "${entry#*:}")
            msg="SIM router login working again at $restored (failing since $since)."
        else
            msg="SIM router login rejected at $since, SMS forwarding and automatic reboot stopped until the password file is updated."
        fi
        queue_mail "$msg" || break
        login_mail=${login_mail#"$entry"}
        login_mail=${login_mail#,}
        save_state
    done
}

load_password() {
    local raw
    [[ -z $fingerprint ]] || return 0
    raw=$(cat "$ROUTER_PASSWORD_FILE" && printf .) || return 1
    raw=${raw%.}
    password=$(printf %s "$raw") || return 1
    fingerprint=$({ printf '%s\n' "$conf_hash" && printf %s "$raw" | sha256sum; } | sha256sum) || return 1
    fingerprint=${fingerprint%% *}
}

login() {
    local encoded response http result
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
        'Invalid Username or Password') return 2 ;;
        ''|ZCFG_SUCCESS) [[ $http == 401 || $http == 403 ]] || return 1 ;;
    esac
    return 4
}

stop_login() {
    login_rejected_hash=$fingerprint
    if [[ -z $login_rejected_at ]]; then
        login_rejected_at=$now
        login_mail=${login_mail:+$login_mail,}$now
    fi
    save_state || exit 1
    record 'router login rejected'
}

try_login() {
    local status previous_count=$login_fail_count previous_at=$login_fail_at
    local count=$login_fail_count
    local previous_hash=$login_hash rejected_hash=$login_rejected_hash
    if ! load_password; then
        if [[ $confirmed == 1 ]]; then say notice 'cannot read router password file'; fi
        return 1
    fi
    [[ $fingerprint != "$login_rejected_hash" ]] || return 1
    if [[ -n $login_rejected_hash ]]; then
        count=1
    elif (( previous_count >= 2 )); then
        stop_login
        return 1
    elif [[ -n $login_fail_at && ( -z $login_hash || $fingerprint == "$login_hash" ) ]] &&
        (( now - login_fail_at < LOGIN_RETRY_MINUTES * 60 )); then
        return 1
    fi
    login_hash=$fingerprint
    login_rejected_hash=
    login_fail_count=$((count + 1))
    login_fail_at=$now
    if ! save_state; then
        login_hash=$previous_hash
        login_rejected_hash=$rejected_hash
        login_fail_count=$previous_count
        login_fail_at=$previous_at
        say notice 'cannot save state, skipping router login'
        return 1
    fi
    if login; then
        login_fail_count=0
        login_fail_at=
        if [[ -n $login_rejected_at ]]; then
            login_mail=${login_mail:+$login_mail,}$login_rejected_at:$now
            login_rejected_at=
        fi
        save_state || exit 1
        return 0
    else
        status=$?
    fi
    case $status in
        1)
            login_fail_count=$count
            login_fail_at=
            if [[ $confirmed == 1 ]]; then say notice 'router login failed, retrying next check'; fi ;;
        3) login_fail_count=$count ;;
        2|4)
            if [[ $status == 2 || $login_fail_count -ge 2 ]]; then
                stop_login
            fi ;;
    esac
    return 1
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
    local messages key line marker found seen=$STATE_DIR/sms-sent complete=0
    local expected count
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
        complete=1
    elif [[ $? == 1 && $sms_parse_failed != 1 ]]; then
        say notice 'failed to parse SIM router SMS inbox'
        sms_parse_failed=1
    fi
    logout
    if [[ ! -f $seen ]] || ! IFS= read -r marker < "$seen" || [[ $marker != baseline ]]; then
        (( complete )) || return 0
        if printf '%s\n' baseline "$messages" | awk -F '\t' 'NF {print $1}' > "$seen.new" &&
            expected=$(printf '%s\n' "$messages" | awk 'length($0) {n++} END {print n+0}') &&
            count=$(awk '
                NR == 1 {if ($0 != "baseline") exit 1; next}
                length($0) != 64 || /[^0-9a-f]/ {exit 1}
                END {print NR-1}
            ' "$seen.new") &&
            [[ $count == "$expected" ]] && mv "$seen.new" "$seen"; then
            say notice "$count existing SIM router SMS marked as seen"
        else
            rm -f "$seen.new"
        fi
        return 0
    fi
    [[ -n $messages ]] || return 0
    save_state
    printf '%s\n' "$messages" | while IFS=$'\t' read -r key line; do
        found=0
        grep -Fxq "$key" "$seen" || found=$?
        (( found )) || continue
        (( found == 1 )) || break
        printf '%s\n' "$key" >> "$seen" || break
        if ! send err "$line"; then
            sed '$d' "$seen" > "$seen.new" && mv "$seen.new" "$seen"
            break
        fi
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
    up_since=
    up_checks=0
    unreachable=0
    lost_since=
}

recover() {
    local msg since=${lost_since:-$down_since}
    if [[ $confirmed == 1 ]] ||
        { [[ -n $lost_since ]] && (( ${up_since:-$now} - lost_since >= DOWN_SECONDS )); }; then
        if [[ -z $up_since ]]; then up_since=$now; fi
        up_checks=$((up_checks + 1))
        (( up_checks >= RECOVER_CHECKS )) || return 0
        msg="Lab uplink was down from $(fmt "$since") to $(fmt "$up_since"), SIM router recovery attempts: $handled."
        queue_mail "$msg"
        append_event "$msg"
        clear_event
        save_state
        return
    elif [[ -n $down_since ]]; then
        say notice "uplink recovered after $((now - since)) seconds, no action needed"
    fi
    clear_event
}

outage() {
    local a recent= count=0
    if [[ $confirmed != 1 && -n $up_since ]]; then down_since=$now; fi
    up_since=
    up_checks=0
    if [[ -z $down_since ]]; then
        down_since=$now
        say notice 'uplink down detected'
    fi
    if ! ping -c 1 -W 3 "$router_host" >/dev/null 2>&1; then
        lost_since=${lost_since:-$down_since}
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
    save_state
    api 15 "Reboot?sessionkey=$session" -X POST --data '' >/dev/null ||
        say notice 'router reboot request failed or timed out, awaiting recovery'
    record "router reboot requested, attempt $handled"
    logout
}

logout() {
    api 20 "UserLogout?sessionkey=$session" -X POST >/dev/null || :
}

unset password raw encoded
fingerprint=
if [[ $1 == login-test ]]; then
    umask 077
    test_dir=$(mktemp -d "${TMPDIR:-/tmp}/sim-watchdog.XXXXXX")
    trap 'rm -rf "$test_dir"' EXIT
    cookies=$test_dir/cookies
    load_password || exit 1
    login || exit $?
    logout
    exit 0
fi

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

login_hash=
login_fail_count=0
login_mail=
login_fail_at=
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
    if [[ $confirmed != 1 && -z $up_since && -n $last_tick ]] && (( now - last_tick > 180 )); then
        down_since=
        lost_since=
        say notice 'monitoring gap exceeded 180 seconds, restarting outage timer'
    fi
    last_tick=$now
    if online; then
        recover
        if [[ -z $down_since ]]; then check_sms; fi
        uplink=1
    else
        outage
        uplink=0
    fi
    save_state
    queue_login_mail
    if [[ $uplink == 1 ]]; then
        while [[ -s $pending ]]; do
            IFS= read -r msg < "$pending" || [[ -n $msg ]]
            tail -n +2 "$pending" > "$pending.new" || break
            send err "$msg" || break
            mv -f "$pending.new" "$pending"
        done
        if [[ -f $pending && ! -s $pending ]]; then rm -f "$pending"; fi
    fi
    if (( i + 1 >= CHECKS_PER_RUN || SECONDS + CHECK_INTERVAL >= 60 )); then break; fi
    remaining=$((CHECK_INTERVAL - (SECONDS - check_start)))
    if (( remaining > 0 )); then sleep "$remaining"; fi
done
