#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"
    export S SW_PATH="$S/bin:$PATH" TZ=UTC
    script="$BATS_TEST_DIRNAME/../sim-watchdog.sh"
    state="$S/install/state/state"
    events="$S/outage/events.log"
    start=1800000000
    t=0
    mkdir -p "$S/bin" "$S/install/state"
    echo down > "$S/net"
    echo ok > "$S/login"
    echo ok > "$S/reboot"
    echo 'dummy password!' > "$S/password"
    : > "$S/curl.log"
    : > "$S/syslog.log"
    closed=$(free_port)
    cat > "$S/conf" <<EOF
INSTALL_DIR=$S/install
ROUTER_URL=https://192.0.2.1
ROUTER_USER=admin
ROUTER_PASSWORD_FILE=$S/password
PING_TARGETS="1.1.1.1 8.8.8.8"
SYSLOG_HOST=127.0.0.1
SYSLOG_PORT=$closed
OUTAGE_DIR=$S/outage
CHECK_INTERVAL=15
CHECKS_PER_RUN=1
DOWN_SECONDS=75
VERIFY_SECONDS=300
MAX_ATTEMPTS_PER_HOUR=3
RECOVER_CHECKS=2
LOGIN_RETRY_MINUTES=10
SMS_INTERVAL=0
PYTHON3=$(command -v python3)
EOF
    cat > "$S/bin/ping" <<'EOF'
#!/bin/bash
echo "$*" >> "$S/ping.log"
if [[ ${!#} == 192.0.2.1 ]]; then
    [[ ! -e $S/router-down ]]
    exit
fi
[[ $(<"$S/net") == up && ! -e $S/ping-fail ]]
EOF
    cat > "$S/bin/dig" <<'EOF'
#!/bin/bash
echo "$*" >> "$S/dig.log"
[[ $(<"$S/net") == up ]] || exit 1
echo 192.0.2.4
EOF
    cat > "$S/bin/sleep" <<'EOF'
#!/bin/bash
echo "$*" >> "$S/sleep.log"
EOF
    cat > "$S/bin/logger" <<'EOF'
#!/bin/bash
while (( $# )); do
    case $1 in
        -p) level=$2; shift 2 ;;
        --) shift; break ;;
        *) shift ;;
    esac
done
printf '%s %s\n' "$level" "$*" >> "$S/syslog.log"
EOF
    cat > "$S/bin/curl" <<'EOF'
#!/bin/bash
set -eu
body=$(cat)
printf 'argv %s\nstdin %s\n' "$*" "$body" >> "$S/curl.log"
for arg in "$@"; do
    case $arg in
        https://192.0.2.1/*) url=$arg ;;
    esac
done
case $url in
    */UserLogin)
        code=401
        case $(<"$S/login") in
            ok) code=200; echo '{"result":"ZCFG_SUCCESS","sessionkey":"42"}' ;;
            timeout) exit 28 ;;
            offline) exit 7 ;;
            empty) code=502 ;;
            html) code=503; echo '<html>error</html>' ;;
            unauthorized) echo '{}' ;;
            forbidden) code=403 ;;
            locked) echo '{"result":"Locked User","replyMsg":"retry=20"}' ;;
            fail) echo '{"result":"Invalid Username or Password"}' ;;
            unknown) code=400; echo '{"result":"ZCFG_FAILURE"}' ;;
            *) printf '{"result":"%s"}' "$(<"$S/login")" ;;
        esac
        if [[ " $* " == *" -w "* ]]; then printf '\n%s' "$code"; fi ;;
    */cgi-bin/DAL\?oid=cellwan_sms) cat "$S/inbox" ;;
    */cgi-bin/DAL\?oid=*)
        if [[ -e $S/slow ]]; then command -p sleep 3; fi
        if [[ -e $S/http-error && ${url##*=} == $(<"$S/http-error") ]]; then
            for arg in "$@"; do [[ $arg != -f ]] || exit 22; done
            echo '<html>403 Forbidden</html>'
            exit 0
        fi
        if [[ -e $S/login-page && ${url##*=} == $(<"$S/login-page") ]]; then
            echo '<html>login</html>'
            exit 0
        fi
        printf '{"oid":"%s"}\n' "${url##*=}" ;;
    */cgi-bin/Log\?action=GET_LOG\&oid=RDM_OID_LOG_CLASSIFY\&iid=\[1,0,0,0,0,0\])
        if [[ -e $S/slow ]]; then command -p sleep 3; fi
        if [[ -e $S/array-log ]]; then
            printf '[\n    {"log":"system"}\n]\n'
        else
            echo '{"log":"system"}'
        fi ;;
    */cgi-bin/Log\?action=GET_LOG\&oid=RDM_OID_LOG_CLASSIFY\&iid=\[2,0,0,0,0,0\])
        if [[ -e $S/slow ]]; then command -p sleep 3; fi
        echo '{"log":"security"}' ;;
    */cgi-bin/Reboot\?sessionkey=42)
        cp "$S/install/state/state" "$S/state-at-reboot"
        cp -a "$S/outage" "$S/outage-at-reboot"
        [[ $(<"$S/reboot") != timeout ]] || exit 28
        echo '{"result":"ZCFG_SUCCESS"}' ;;
    */cgi-bin/UserLogout\?sessionkey=42) echo '{"result":"ZCFG_SUCCESS"}' ;;
    *) exit 22 ;;
esac
EOF
    cat > "$S/listen.py" <<'EOF'
import os, shutil, socket, sys, time
mode, portfile, out, port = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", port))
if mode == "stall":
    s.listen(0)
    held = []
    for _ in range(4):
        c = socket.socket()
        c.setblocking(False)
        c.connect_ex(s.getsockname())
        held.append(c)
else:
    s.listen(16)
with open(portfile + ".tmp", "w") as f:
    f.write(str(s.getsockname()[1]))
os.rename(portfile + ".tmp", portfile)
if mode == "stall":
    time.sleep(600)
while True:
    c, _ = s.accept()
    data = b""
    while True:
        chunk = c.recv(4096)
        if not chunk:
            break
        data += chunk
    c.close()
    if b"<131>" in data:
        shutil.copy(os.environ["S"] + "/install/state/state", os.environ["S"] + "/state-at-mail")
    with open(out, "ab") as f:
        f.write(data)
EOF
    chmod +x "$S"/bin/*
}

teardown() {
    if [ -e "$S/listener.pid" ]; then kill "$(<"$S/listener.pid")" 2>/dev/null || :; fi
    rm -rf "$S"
}

listen() {
    rm -f "$S/port"
    python3 "$S/listen.py" "$1" "$S/port" "$S/received" "${2:-0}" >/dev/null 2>&1 &
    echo $! > "$S/listener.pid"
    for _ in $(seq 50); do
        [ -s "$S/port" ] && break
        command -p sleep 0.1
    done
    port=$(<"$S/port")
}

free_port() {
    python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'
}

use_syslog() {
    sed -i "s/^SYSLOG_HOST=.*/SYSLOG_HOST=127.0.0.1/; s/^SYSLOG_PORT=.*/SYSLOG_PORT=$1/" "$S/conf"
    rm -f "$S/bin/sleep"
}

run_at() {
    SW_NOW=$((start + $1)) bash "$script" run "$S/conf" </dev/null
}

through() {
    while (( t <= $1 )); do
        run_at "$t"
        t=$((t + 15))
    done
}

fmt() {
    date -d "@$((start + $1))" '+%Y-%m-%d %H:%M:%S'
}

calls() {
    [ "$(grep -c "^argv .*/$1" "$S/curl.log")" -eq "$2" ]
}

sent() {
    if [ -e "$S/received" ]; then grep -c '^<131>' "$S/received" || :; else echo 0; fi
}

errors() {
    for _ in $(seq 30); do
        [ "$(sent)" -lt "$1" ] || break
        command -p sleep 0.1
    done
    [ "$(sent)" -eq "$1" ]
    run grep -c '^local0.err ' "$S/syslog.log"
    [ "$output" -eq 0 ]
    if [ "$1" -eq 0 ]; then
        [ ! -e "$S/install/state/pending-mail" ] || [ -e "$S/listener.pid" ]
    fi
    if [ "$#" -gt 1 ]; then
        grep '^<131>' "$S/received" | grep -F "sim-watchdog: $2"
    fi
}

mail_listener() {
    listen record
    use_syslog "$port"
}

mail() {
    printf 'Lab uplink was down from %s to %s, SIM router recovery attempts: %s.' "$(fmt "$1")" "$(fmt "$2")" "$3"
}

@test "斷線未滿 75 秒就恢復，不登入、不重開、不寄信" {
    through 60
    grep -Fx "down_since=$start" "$state"
    echo up > "$S/net"
    through 75
    calls UserLogin 0
    calls Reboot 0
    errors 0
    grep -Fx 'local0.notice uplink recovered after 75 seconds, no action needed' "$S/syslog.log"
}

@test "斷線滿 75 秒先存七份資料並寫入狀態，再重開一次" {
    through 60
    [ ! -s "$S/curl.log" ]
    through 75
    calls UserLogin 1
    calls Reboot 1
    errors 0
    now=$((start + 75))
    stamp=$(date -d "@$now" +%Y%m%d-%H%M%S)
    dir="$S/outage/$stamp"
    [ "$(stat -c %a "$S/outage")" = 700 ]
    [ "$(stat -c %a "$dir")" = 700 ]
    for oid in cellwan_status cellwan_band cellwan_wait_state cellwan_mgmt status; do
        grep -Fx "{\"oid\":\"$oid\"}" "$dir/$oid.json"
    done
    grep -Fx '{"log":"system"}' "$dir/system-log.json"
    grep -Fx '{"log":"security"}' "$dir/security-log.json"
    diff -r "$dir" "$S/outage-at-reboot/$stamp"
    awk '/^argv .*\/cgi-bin\/(DAL|Log)\?/ { if (reboot) exit 1; gets++ }
         /^argv .*\/cgi-bin\/Reboot\?/ { reboot=1 }
         END { if (!reboot || gets != 7) exit 1 }' "$S/curl.log"
    grep -Fx "reboot_at=$now" "$S/state-at-reboot"
    grep -Fx "attempts=$now" "$S/state-at-reboot"
    grep -Fx 'handled=1' "$S/state-at-reboot"
    grep -F 'uplink down since' "$events"
}

@test "存證卡住時，仍在 10 秒內送出重開" {
    through 60
    touch "$S/slow"
    SECONDS=0
    through 75
    elapsed=$SECONDS
    calls Reboot 1
    [ "$elapsed" -lt 10 ]
}

@test "一次執行依間隔檢查多次" {
    sed -i 's/^CHECKS_PER_RUN=.*/CHECKS_PER_RUN=4/' "$S/conf"
    echo up > "$S/net"
    run_at 0
    [ "$(grep -c -- '-c 1 -W 3 1.1.1.1' "$S/ping.log")" -eq 4 ]
    [ "$(grep -cxE '1[45]' "$S/sleep.log")" -eq 3 ]
}

@test "ping 很慢時，兩次檢查開始相隔不超過 20 秒" {
    sed -i 's/^CHECKS_PER_RUN=.*/CHECKS_PER_RUN=2/' "$S/conf"
    cat > "$S/bin/ping" <<'EOF'
#!/bin/bash
[[ ${!#} == 192.0.2.1 ]] && exit 0
[[ ${!#} == 1.1.1.1 ]] && date +%s >> "$S/check-start.log"
command -p sleep 3
exit 1
EOF
    run_at 0
    mapfile -t starts < "$S/check-start.log"
    mapfile -t waits < <(grep -vx 2 "$S/sleep.log")
    [ "${#starts[@]}" -eq 2 ]
    [ "${#waits[@]}" -eq 1 ]
    gap=$((starts[1] - starts[0] + waits[0]))
    [ "$gap" -le 20 ]
}

@test "重開後恢復，連續兩次正常才寄一封信，含發生、恢復時間與處理次數" {
    mail_listener
    through 390
    calls Reboot 2
    errors 0
    echo up > "$S/net"
    through 405
    errors 0
    through 420
    errors 1 "$(mail 0 405 2)"
    through 1200
    errors 1
    [ "$(grep -c 'uplink down since' "$events")" -eq 1 ]
    [ "$(wc -l < "$events")" -le 6 ]
}

@test "長時間斷線每小時最多處理 3 次，達上限只記錄一次不寄信，滿一小時再試" {
    through 3660
    calls Reboot 3
    errors 0
    [ "$(grep -c 'recovery attempts within the last hour' "$S/syslog.log")" -eq 1 ]
    [ "$(grep -c 'recovery attempts within the last hour' "$events")" -eq 1 ]
    through 3675
    calls Reboot 4
    errors 0
}

@test "一次事件只寄 1 封：帳號暫時鎖定、多次重開、達上限與中途短暫恢復都不寄信" {
    mail_listener
    echo locked > "$S/login"
    through 600
    calls UserLogin 1
    echo ok > "$S/login"
    through 1800
    calls Reboot 3
    errors 0
    echo up > "$S/net"
    through 1815
    echo down > "$S/net"
    through 1890
    errors 0
    echo up > "$S/net"
    through 1920
    errors 1 "$(mail 0 1905 3)"
    through 2400
    errors 1
}

@test "跨事件共用每小時 3 次上限，每個事件各寄一封" {
    mail_listener
    for i in 1 2 3; do
        echo down > "$S/net"
        through $((t + 75))
        echo up > "$S/net"
        through $((t + 15))
    done
    calls Reboot 3
    errors 3
    echo down > "$S/net"
    through $((t + 300))
    calls Reboot 3
    errors 3
}

@test "登入逾時下次檢查就重試" {
    echo timeout > "$S/login"
    through 75
    calls UserLogin 1
    through 90
    calls UserLogin 2
    calls Reboot 0
    errors 0
}

@test "帳號暫時鎖定滿 10 分鐘才重試" {
    echo locked > "$S/login"
    through 660
    calls UserLogin 1
    grep -Fx "login_fail_at=$((start + 75))" "$state"
    grep -Fx "login_rejected_hash=" "$state"
    through 675
    calls UserLogin 2
    calls Reboot 0
    errors 0
}

@test "路由器一開始就 ping 不到，不登入、不重開，只記錄一次，恢復後寄一封" {
    mail_listener
    touch "$S/router-down"
    through 300
    calls UserLogin 0
    calls Reboot 0
    errors 0
    [ "$(grep -c 'SIM router unreachable from NAS, skipping recovery' "$S/received")" -eq 1 ]
    rm "$S/router-down"
    echo up > "$S/net"
    through 360
    calls UserLogin 0
    calls Reboot 0
    errors 1 "$(mail 0 315 0)"
    grep -F "$(mail 0 315 0)" "$events"
}

@test "路由器重新可達時從頭計時，開機中恢復不重開，總時間滿 75 秒仍寄一封" {
    mail_listener
    touch "$S/router-down"
    through 90
    rm "$S/router-down"
    through 105
    echo up > "$S/net"
    through 135
    calls UserLogin 0
    calls Reboot 0
    errors 1 "$(mail 0 120 0)"
}

@test "路由器不可達但斷線未滿 75 秒就恢復，不寄信" {
    touch "$S/router-down"
    through 45
    rm "$S/router-down"
    echo up > "$S/net"
    through 120
    errors 0
    grep -Fx 'down_since=' "$state"
}

@test "路由器不可達後短暫恢復又斷，最後恢復只寄一封並沿用最初時間" {
    mail_listener
    touch "$S/router-down"
    through 90
    rm "$S/router-down"
    echo up > "$S/net"
    through 105
    echo down > "$S/net"
    through 135
    echo up > "$S/net"
    through 180
    calls Reboot 0
    errors 1 "$(mail 0 150 0)"
}

@test "路由器不可達事件短暫恢復後又斷，重開前仍要重新等滿 75 秒" {
    touch "$S/router-down"
    through 15
    rm "$S/router-down"
    through 75
    echo up > "$S/net"
    through 90
    echo down > "$S/net"
    through 165
    calls UserLogin 0
    calls Reboot 0
    through 180
    calls Reboot 1
}

@test "路由器不可達事件首次恢復後監控中斷超過 180 秒，仍寄一封" {
    mail_listener
    touch "$S/router-down"
    through 75
    rm "$S/router-down"
    echo up > "$S/net"
    through 90
    t=285
    through 300
    errors 1 "$(mail 0 90 0)"
}

@test "路由器重新可達後重開才恢復，信中保留最初斷線時間" {
    mail_listener
    touch "$S/router-down"
    through 90
    rm "$S/router-down"
    through 180
    calls Reboot 1
    echo up > "$S/net"
    through 210
    errors 1 "$(mail 0 195 1)"
}

@test "監控中斷超過 180 秒，未成立的路由器不可達紀錄不沿用" {
    printf 'last_tick=%s\ndown_since=%s\nlost_since=%s\n' \
        "$((start - 181))" "$((start - 7200))" "$((start - 7200))" > "$state"
    echo up > "$S/net"
    through 30
    errors 0
    grep -Fx 'lost_since=' "$state"
}

@test "路由器重新可達後外網仍不通，滿 75 秒才重開" {
    touch "$S/router-down"
    through 90
    rm "$S/router-down"
    through 165
    calls Reboot 0
    through 180
    calls Reboot 1
}

@test "重開後路由器暫時 ping 不到，事件仍保留並在恢復時寄信" {
    mail_listener
    through 75
    calls Reboot 1
    touch "$S/router-down"
    through 300
    grep -Fx "down_since=$start" "$state"
    grep -Fx 'confirmed=1' "$state"
    rm "$S/router-down"
    echo up > "$S/net"
    through 330
    errors 1 "$(mail 0 315 1)"
}

@test "重開 POST 逾時仍等待驗證時間，不提早重送" {
    echo timeout > "$S/reboot"
    through 75
    calls Reboot 1
    grep -Fx "reboot_at=$((start + 75))" "$state"
    through 360
    calls Reboot 1
    through 375
    calls Reboot 2
    errors 0
}

@test "上次執行超過 180 秒，未成立的斷線重新計時" {
    printf 'last_tick=%s\ndown_since=%s\n' "$((start - 181))" "$((start - 7200))" > "$state"
    echo "login_fail_at=$start" >> "$state"
    run_at 0
    grep -Fx "login_fail_at=$start" "$state"
    grep -Fx "down_since=$start" "$state"
    calls UserLogin 0
    calls Reboot 0
}

@test "上次執行超過 180 秒，已成立的事件保留開始時間與處理次數" {
    mail_listener
    printf 'last_tick=%s\ndown_since=%s\nconfirmed=1\nhandled=2\nattempts=%s,%s\n' \
        "$((start - 181))" "$((start - 600))" "$((start - 600))" "$((start - 300))" > "$state"
    run_at 0
    grep -Fx "down_since=$((start - 600))" "$state"
    grep -Fx 'handled=3' "$state"
    echo up > "$S/net"
    t=15
    through 30
    errors 1 "$(mail -600 15 3)"
}

@test "所有 ping 失敗，即使 DNS 仍有回應也判定斷線" {
    echo up > "$S/net"
    touch "$S/ping-fail"
    run_at 0
    grep -Fx -- '-c 1 -W 3 1.1.1.1' "$S/ping.log"
    grep -Fx -- '-c 1 -W 3 8.8.8.8' "$S/ping.log"
    grep -Fx "down_since=$start" "$state"
}

@test "Syslog 計時子程序不繼承 EXIT trap，主程序結束時清除鎖" {
    listen stall
    use_syslog "$port"
    sleep() {
        trap -p EXIT > "$S/timer-trap"
        command sleep "$@"
    }
    export -f sleep
    run run_at 0
    [ -f "$S/timer-trap" ]
    [ ! -s "$S/timer-trap" ]
    [ "$status" -eq 0 ]
    [ ! -e "$S/install/state/lock" ]
}

@test "Syslog 連線卡住時，幾秒內改用本機 logger,不拖慢檢查" {
    listen stall
    use_syslog "$port"
    printf 'last_tick=%s\ndown_since=%s\n' "$((start - 15))" "$((start - 30))" > "$state"
    echo up > "$S/net"
    SECONDS=0
    SW_NOW=$start timeout 20 bash "$script" run "$S/conf" </dev/null
    [ "$SECONDS" -lt 8 ]
    grep -F 'local0.notice uplink recovered after 30 seconds' "$S/syslog.log"
}

@test "恢復信經 TCP 送到 Syslog,一次事件只送 1 封" {
    listen record
    use_syslog "$port"
    through 75
    calls Reboot 1
    echo up > "$S/net"
    through 600
    [ "$(grep -c '^<131>' "$S/received")" -eq 1 ]
    grep '^<131>' "$S/received" | grep -F "sim-watchdog: $(mail 0 90 1)"
    errors 1
}

@test "未設定 SYSLOG_PORT 時，恢復信使用連接埠 514" {
    unset SYSLOG_PORT
    mail_listener
    sed -i '/^SYSLOG_PORT=/d' "$S/conf"
    cat >> "$S/conf" <<'EOF'
ping() {
    printf '%s\n' "$SYSLOG_PORT" > "$S/default-port"
    SYSLOG_PORT=$(<"$S/port")
    command ping "$@"
}
EOF
    through 75
    echo up > "$S/net"
    through 105
    [ "$(<"$S/default-port")" = 514 ]
    errors 1 "$(mail 0 90 1)"
}

@test "Syslog 故障期間兩個事件先後恢復，兩封信都保留並依序補寄" {
    through 75
    echo up > "$S/net"
    through 105
    echo down > "$S/net"
    through 195
    echo up > "$S/net"
    through 225
    printf '%s\n' "$(mail 0 90 1)" "$(mail 120 210 1)" > "$S/expected"
    cmp "$S/expected" "$S/install/state/pending-mail"
    mail_listener
    through 240
    errors 2
    sed -n 's/^<131>.* sim-watchdog: //p' "$S/received" > "$S/messages"
    cmp "$S/expected" "$S/messages"
    [ ! -e "$S/install/state/pending-mail" ]
}

@test "恢復信已入列但事件尚未存檔，重試時不重複追加" {
    through 75
    echo up > "$S/net"
    through 90
    printf '%s\n' "$(mail 0 90 1)" > "$S/expected"
    cp "$S/expected" "$S/install/state/pending-mail"
    through 105
    cmp "$S/expected" "$S/install/state/pending-mail"
    grep -Fx 'confirmed=0' "$state"
}

@test "補寄時寫入暫存檔失敗，不送信、保留全部待寄信並更新監控狀態" {
    mail_listener
    echo up > "$S/net"
    : > "$state"
    printf '%s\n' "$(mail 0 90 1)" "$(mail 120 210 1)" > "$S/expected"
    cp "$S/expected" "$S/install/state/pending-mail"
    ln -s /dev/full "$S/install/state/pending-mail.new"
    run_at 240
    errors 0
    cmp "$S/expected" "$S/install/state/pending-mail"
    grep -Fx "last_tick=$((start + 240))" "$state"
}

@test "第一封補寄成功、第二封失敗時，只保留第二封" {
    mail_listener
    echo up > "$S/net"
    : > "$state"
    printf '%s\n' "$(mail 0 90 1)" "$(mail 120 210 1)" > "$S/install/state/pending-mail"
    cat >> "$S/conf" <<'EOF'
printf() {
    if [[ $2 == 131 && -e $S/first-sent ]]; then
        builtin printf '%s' "${!#}" > "$S/failed"
        return 1
    fi
    builtin printf "$@" || return 1
    if [[ $2 == 131 ]]; then touch "$S/first-sent"; fi
}
EOF
    run_at 240
    errors 1 "$(mail 0 90 1)"
    [ "$(<"$S/failed")" = "$(mail 120 210 1)" ]
    [ "$(<"$S/install/state/pending-mail")" = "$(mail 120 210 1)" ]
    rm "$S/first-sent"
    run_at 255
    errors 2 "$(mail 120 210 1)"
    [ ! -e "$S/install/state/pending-mail" ]
}

@test "Syslog 收不到恢復信時保留待寄並清除事件，收得到後只補寄 1 封" {
    p=$(free_port)
    use_syslog "$p"
    through 75
    calls Reboot 1
    echo up > "$S/net"
    through 120
    grep -Fx 'confirmed=0' "$state"
    grep -Fx 'down_since=' "$state"
    [ -s "$S/install/state/pending-mail" ]
    run grep -c '^local0.err ' "$S/syslog.log"
    [ "$output" -eq 0 ]
    listen record "$p"
    through 135
    [ "$(grep -c '^<131>' "$S/received")" -eq 1 ]
    grep '^<131>' "$S/received" | grep -F "$(mail 0 90 1)"
    [ ! -e "$S/install/state/pending-mail" ]
    echo down > "$S/net"
    through 150
    echo up > "$S/net"
    through 300
    errors 1
}

@test "每小時上限以實際送出重開的時間計算" {
    real=$(date +%s)
    printf 'last_tick=%s\ndown_since=%s\n' "$((real - 15))" "$((real - 75))" > "$state"
    touch "$S/slow"
    bash "$script" run "$S/conf" </dev/null
    calls Reboot 1
    sent=$(sed -n 's/^attempts=//p' "$S/state-at-reboot")
    [ "$((sent - real))" -ge 3 ]
}

@test "存證回應 HTTP 錯誤時不存錯誤頁，紀錄失敗項目，仍送出重開" {
    echo cellwan_band > "$S/http-error"
    through 75
    calls Reboot 1
    dir="$S/outage/$(date -d "@$((start + 75))" +%Y%m%d-%H%M%S)"
    [ ! -e "$dir/cellwan_band.json" ]
    grep -Fx '{"oid":"cellwan_status"}' "$dir/cellwan_status.json"
    grep '^local0.notice .*failed.*cellwan_band' "$S/syslog.log"
    run grep -Fx "local0.notice saved router state to $dir" "$S/syslog.log"
    [ "$status" -ne 0 ]
}

@test "存證回應不是 JSON 時不存檔，紀錄失敗項目" {
    echo status > "$S/login-page"
    through 75
    calls Reboot 1
    dir="$S/outage/$(date -d "@$((start + 75))" +%Y%m%d-%H%M%S)"
    [ ! -e "$dir/status.json" ]
    grep '^local0.notice .*failed.*status' "$S/syslog.log"
}

@test "存證回應是 JSON 陣列時照常保存" {
    touch "$S/array-log"
    through 75
    dir="$S/outage/$(date -d "@$((start + 75))" +%Y%m%d-%H%M%S)"
    grep -Fx '    {"log":"system"}' "$dir/system-log.json"
    grep -Fx "local0.notice saved router state to $dir" "$S/syslog.log"
}

@test "送出恢復信前已把清除後的事件存檔，中斷後不會重寄" {
    mail_listener
    through 75
    echo up > "$S/net"
    through 105
    errors 1 "$(mail 0 90 1)"
    grep -Fx 'confirmed=0' "$S/state-at-mail"
    grep -Fx 'down_since=' "$S/state-at-mail"
}

@test "登入密碼只透過 stdin 傳送，curl 參數不含明文或編碼" {
    through 75
    calls UserLogin 1
    password=$(cat "$S/password")
    encoded=$(printf %s "$password" | base64)
    grep '^argv ' "$S/curl.log" > "$S/args"
    grep -F -- '--data @-' "$S/args"
    grep '^stdin ' "$S/curl.log" | grep -F "\"Input_Passwd\":\"$encoded\""
    [ "$(grep -Fc -e "$password" -e "$encoded" "$S/args")" -eq 0 ]
}

@test "PING_TARGETS 空白時拒絕執行並記錄，路由器正常也不重開" {
    sed -i 's/^PING_TARGETS=.*/PING_TARGETS=""/' "$S/conf"
    echo up > "$S/net"
    passed=0
    while (( t <= 600 )); do
        run run_at "$t"
        if [ "$status" -eq 0 ]; then passed=$((passed + 1)); fi
        t=$((t + 15))
    done
    calls Reboot 0
    calls UserLogin 0
    [ "$passed" -eq 0 ]
    grep -F 'local0.notice' "$S/syslog.log" | grep -F PING_TARGETS
}

@test "SYSLOG_HOST、ROUTER_URL、ROUTER_USER 空白時拒絕執行並記錄，不登入也不重開" {
    cp "$S/conf" "$S/conf.orig"
    for key in SYSLOG_HOST ROUTER_URL ROUTER_USER; do
        sed "s/^$key=.*/$key=/" "$S/conf.orig" > "$S/conf"
        rm -f "$state"
        : > "$S/syslog.log"
        passed=0
        for t in 0 75 150; do
            run run_at "$t"
            if [ "$status" -eq 0 ]; then passed=$((passed + 1)); fi
        done
        calls Reboot 0
        calls UserLogin 0
        [ "$passed" -eq 0 ]
        grep -F 'local0.notice' "$S/syslog.log" | grep -F "$key"
    done
}

@test "SYSLOG_HOST 空白時保留待寄的恢復信" {
    sed -i 's/^SYSLOG_HOST=.*/SYSLOG_HOST=/' "$S/conf"
    echo up > "$S/net"
    mail 0 90 1 > "$S/install/state/pending-mail"
    cp "$S/install/state/pending-mail" "$S/pending.orig"
    for t in 0 15 30; do
        run run_at "$t"
    done
    cmp "$S/pending.orig" "$S/install/state/pending-mail"
}

sms_setup() {
    seen="$S/install/state/sms-sent"
    if [[ $1 == baseline ]]; then echo baseline > "$seen"; fi
    sed -i '/^SMS_INTERVAL=/d' "$S/conf"
    echo up > "$S/net"
    cat > "$S/inbox" <<'EOF'
{"result":"ZCFG_SUCCESS","Object":[{"SMS_Inbox":[
{"State":0,"From":"+886","FromType":145,"TimeStamp":"26/12/31,12:34:56+32","CharacterSet":0,"Content":"code\n1234\u0001end"},
{"State":2,"From":"123","FromType":129,"TimeStamp":"26/12/31,12:35:56+32","CharacterSet":1,"Content":"outgoing"}
]}]}
EOF
}

@test "首次只記錄既有簡訊，之後只寄一封新簡訊" {
    sms_setup
    sed -i '2i{"From":"Bank","TimeStamp":"26/12/31,12:35","Content":"old"},' "$S/inbox"
    mail_listener
    run_at 0
    errors 0
    [ "$(head -n 1 "$seen")" = baseline ]
    [ "$(grep -Ec '^[0-9a-f]{64}$' "$seen")" -eq 2 ]
    sed -i '2i{"From":"Bank","TimeStamp":"26/12/31,12:36","Content":"new"},' "$S/inbox"
    run_at 601
    run_at 1202
    errors 1 'SIM router SMS from Bank at 2026-12-31 12:36: new'
    [ "$(grep -c '^<133>.*2 existing SIM router SMS marked as seen$' "$S/received")" -eq 1 ]
}

@test "狀態檔遺失、空白或首行錯誤都重新記錄，不重寄" {
    sms_setup baseline
    mail_listener
    run_at 0
    errors 1
    for mode in missing empty broken; do
        case $mode in
            missing) rm "$seen" ;;
            empty) : > "$seen" ;;
            broken) printf 'broken\nbaseline\n' > "$seen" ;;
        esac
        t=$((t + 601))
        run_at "$t"
        [ "$(head -n 1 "$seen")" = baseline ]
        [ "$(wc -l < "$seen")" -eq 2 ]
        grep -Ex '[0-9a-f]{64}' "$seen"
    done
    errors 1
}

@test "首次收件匣為空也寫入標記，之後第一則簡訊照寄" {
    sms_setup
    mv "$S/inbox" "$S/original"
    echo '{"result":"ZCFG_SUCCESS","Object":[{"SMS_Inbox":[]}]}' > "$S/inbox"
    mail_listener
    run_at 0
    [ "$(<"$seen")" = baseline ]
    mv "$S/original" "$S/inbox"
    run_at 601
    errors 1 'SIM router SMS from +886 at 2026-12-31 12:34: code 1234 end'
    grep '^<133>.*0 existing SIM router SMS marked as seen$' "$S/received"
}

@test "建立簡訊標記不用 here-string 或 here-document，雜湊筆數不足時不建立標記" {
    sms_setup
    cat >> "$S/conf" <<'END'
printf() {
    if [[ ${2-} == baseline ]]; then
        builtin printf 'baseline\n'
        return 0
    fi
    builtin printf "$@"
}
END
    mail_listener
    run_at 0
    [ ! -e "$seen" ]
    [ ! -e "$seen.new" ]
    errors 0
    body=$(sed -n '/^check_sms() {$/,/^}$/p' "$script")
    [[ -n $body && $body != *'<<'* ]]
}

@test "首次寫入中途失敗時保留原檔，不寄信，下次重做" {
    sms_setup
    echo old > "$seen"
    cat >> "$S/conf" <<'END'
printf() {
    if [[ -e $S/full && $2 == baseline ]]; then
        builtin printf 'baseline\n'
        return 1
    fi
    builtin printf "$@"
}
END
    touch "$S/full"
    mail_listener
    run_at 0
    [ "$(<"$seen")" = old ]
    [ ! -e "$seen.new" ]
    rm "$S/full"
    run_at 601
    [ "$(head -n 1 "$seen")" = baseline ]
    grep -Ex '[0-9a-f]{64}' "$seen"
    errors 0
}

@test "首次查詢無回應或解析不完整不建立標記，成功後先記錄既有簡訊" {
    sms_setup
    mail_listener
    cp "$S/inbox" "$S/original"
    : > "$S/inbox"
    run_at 0
    [ ! -e "$seen" ]
    sed '2i{},' "$S/original" > "$S/inbox"
    run_at 601
    [ ! -e "$seen" ]
    mv "$S/original" "$S/inbox"
    run_at 1202
    [ "$(head -n 1 "$seen")" = baseline ]
    grep -Ex '[0-9a-f]{64}' "$seen"
    errors 0
}

@test "轉寄收件匣簡訊為一行，略過寄件匣，只登入、讀取與登出" {
    sms_setup baseline
    mail_listener
    run_at 0
    errors 1 'SIM router SMS from +886 at 2026-12-31 12:34: code 1234 end'
    [ "$(wc -l < "$S/received")" -eq 1 ]
    [ "$(grep '^argv ' "$S/curl.log" | awk '{print $NF}')" = 'https://192.0.2.1/UserLogin
https://192.0.2.1/cgi-bin/DAL?oid=cellwan_sms
https://192.0.2.1/cgi-bin/UserLogout?sessionkey=42' ]
    grep '^argv .* -X POST .*UserLogout' "$S/curl.log"
    ! grep 'cellwan_sms' "$S/curl.log" | grep -E ' -X (POST|PUT|DELETE)| --data| -d ' || false
    grep -Ex '[0-9a-f]{64}' "$S/install/state/sms-sent"
    ! grep -rF '1234 end' "$S/install/state" "$S/syslog.log" "$S/curl.log" || false
    [ ! -e "$events" ]
}

@test "簡訊檢查間隔跨次執行，查詢失敗或資料不完整後也不重寄" {
    sms_setup baseline
    mail_listener
    run_at 0
    run_at 599
    calls UserLogin 1
    cp "$S/inbox" "$S/original"
    echo '{"result":"ZCFG_FAILURE","Object":[{"SMS_Inbox":[]}]}' > "$S/inbox"
    run_at 601
    echo '{"result":"ZCFG_SUCCESS","Object":[{}]}' > "$S/inbox"
    run_at 1202
    cp "$S/original" "$S/inbox"
    run_at 1803
    calls UserLogout 4
    errors 1
}

@test "簡訊送出失敗後下次查詢重試，成功後不重寄" {
    sms_setup baseline
    run_at 0
    [ "$(<"$seen")" = baseline ]
    errors 0
    mail_listener
    run_at 601
    run_at 1202
    errors 1 'SIM router SMS from +886 at 2026-12-31 12:34: code 1234 end'
}

@test "記錄檔讀不到時不寄簡訊，避免重複寄" {
    sms_setup baseline
    mail_listener
    printf '#!/bin/sh\nexit 2\n' > "$S/bin/grep"
    chmod +x "$S/bin/grep"
    run_at 0
    rm "$S/bin/grep"
    errors 0
    run_at 601
    run_at 1202
    errors 1 'SIM router SMS from +886 at 2026-12-31 12:34: code 1234 end'
}

@test "每則簡訊各寄一封，解碼 GSM 寄件者、中文與表情符號" {
    sms_setup baseline
    cat > "$S/inbox" <<'EOF'
{"result":"ZCFG_SUCCESS","Object":[{"SMS_Inbox":[
{"State":1,"From":"414200","FromType":208,"TimeStamp":"26/12/31,12:34:56+32","CharacterSet":2,"Content":"4E2D6587D83DDE00"},
{"State":1,"From":"414200","FromType":208,"TimeStamp":"26/12/31,12:34:56+32","CharacterSet":1,"Content":"hello"}
]}]}
EOF
    mail_listener
    run_at 0
    errors 2 'SIM router SMS from AB@ at 2026-12-31 12:34: 中文😀'
    grep -F '12:34: hello' "$S/received"
}

@test "關閉簡訊時不登入，啟用後斷線及等待確認恢復期間不查詢" {
    sms_setup
    echo SMS_INTERVAL=0 >> "$S/conf"
    run_at 0
    calls UserLogin 0
    echo SMS_INTERVAL=1 >> "$S/conf"
    echo down > "$S/net"
    run_at 15
    run_at 90
    echo up > "$S/net"
    run_at 105
    calls 'DAL?oid=cellwan_sms' 0
    run_at 120
    calls 'DAL?oid=cellwan_sms' 1
}

@test "簡訊遭拒後即使跨過監控間隔再斷線也只登入一次，照常記錄及寄斷線恢復信" {
    sms_setup
    mail_listener
    echo fail > "$S/login"
    run_at 0
    errors 1 "SIM router login rejected at $(fmt 0), SMS forwarding and automatic reboot stopped until the password file is updated."
    touch "$S/conf" "$S/password"
    run_at 601
    echo down > "$S/net"
    run_at 616
    run_at 691
    grep -F 'starting recovery' "$events"
    echo up > "$S/net"
    run_at 706
    run_at 721
    calls UserLogin 1
    calls Reboot 0
    errors 2 "$(mail 616 706 0)"
}

@test "斷線登入遭拒時保留待寄信，恢復後簡訊仍不登入" {
    sms_setup
    mail_listener
    echo down > "$S/net"
    echo fail > "$S/login"
    run_at 0
    run_at 75
    run_at 675
    errors 0
    grep -F "SIM router login rejected at $(fmt 75)" "$S/install/state/pending-mail"
    echo up > "$S/net"
    run_at 690
    run_at 705
    calls UserLogin 1
    errors 2 "$(mail 0 690 0)"
}

@test "換錯密碼只再試一次，改設定立即登入成功，停止與恢復各寄一次" {
    sms_setup
    mail_listener
    echo '{"result":"ZCFG_SUCCESS","Object":[{"SMS_Inbox":[]}]}' > "$S/inbox"
    echo fail > "$S/login"
    run_at 0
    errors 1
    grep -Ex 'login_rejected_hash=[0-9a-f]{64}' "$S/state-at-mail"
    ! grep -E 'dummy password|admin' "$state" || false
    echo wrong > "$S/password"
    run_at 15
    run_at 30
    calls UserLogin 2
    errors 1
    echo ROUTER_USER=other >> "$S/conf"
    echo ok > "$S/login"
    run_at 45
    run_at 60
    calls 'DAL?oid=cellwan_sms' 1
    errors 2 "SIM router login working again at $(fmt 45) (failing since $(fmt 0))."
    grep -Fx 'login_rejected_hash=' "$state"
    grep -Fx 'login_rejected_at=' "$state"
}

@test "關閉簡訊時登入恢復信等斷線登入成功才入列" {
    echo fail > "$S/login"
    run_at 0
    run_at 75
    echo up > "$S/net"
    echo changed > "$S/password"
    echo ok > "$S/login"
    run_at 90
    run_at 105
    calls UserLogin 1
    echo down > "$S/net"
    run_at 120
    run_at 195
    calls Reboot 1
    grep -Fx "SIM router login working again at $(fmt 195) (failing since $(fmt 75))." "$S/install/state/pending-mail"
}

@test "忙碌、空回應、HTML 或連線失敗不停止簡訊登入" {
    sms_setup
    echo SMS_INTERVAL=1 >> "$S/conf"
    for reply in 'Duplicated login' 'Maxium number of login account has reached' empty html offline timeout ok; do
        echo "$reply" > "$S/login"
        run_at "$t"
        t=$((t + 15))
    done
    calls UserLogin 7
    calls 'DAL?oid=cellwan_sms' 1
    errors 0
}

@test "401、403 和未知失敗等滿間隔再試，第二次停止" {
    for reply in unauthorized forbidden unknown; do
        rm -f "$state"
        : > "$S/curl.log"
        echo "$reply" > "$S/login"
        run_at 0
        run_at 75
        grep -Fx "login_fail_at=$((start + 75))" "$state"
        run_at 674
        calls UserLogin 1
        run_at 675
        run_at 1275
        calls UserLogin 2
        grep -Ex 'login_rejected_hash=[0-9a-f]{64}' "$state"
    done
}

@test "簡訊遇到暫時鎖定時與斷線流程共用重試間隔" {
    sms_setup
    echo SMS_INTERVAL=1 >> "$S/conf"
    echo locked > "$S/login"
    run_at 0
    run_at 15
    echo down > "$S/net"
    run_at 30
    run_at 105
    run_at 599
    calls UserLogin 1
    run_at 600
    calls UserLogin 2
    echo up > "$S/net"
    echo ok > "$S/login"
    run_at 615
    run_at 630
    run_at 1199
    calls UserLogin 2
    run_at 1200
    calls 'DAL?oid=cellwan_sms' 1
    grep -Fx 'login_fail_at=' "$state"
}

@test "簡訊容許無效 UTF-8 和未跳脫的控制字元" {
    sms_setup baseline
    printf '{"result":"ZCFG_SUCCESS","Object":[{"SMS_Inbox":[{"State":0,"From":"+886","FromType":145,"TimeStamp":"26/12/31,12:34","CharacterSet":0,"Content":"a\xff\nb"}]}]}' > "$S/inbox"
    mail_listener
    run_at 0
    errors 1 'SIM router SMS from +886 at 2026-12-31 12:34: a� b'
}

@test "簡訊寄件者或內容無法解碼時保留原值，只略過狀態 2 和 3" {
    sms_setup baseline
    cat > "$S/inbox" <<'EOF'
{"result":"ZCFG_SUCCESS","Object":[{"SMS_Inbox":[
{"State":0,"From":"Bank","FromType":208,"TimeStamp":"26/12/31,12:34","CharacterSet":2,"Content":"4E2D"},
{"State":1,"From":"FF","FromType":208,"TimeStamp":"26/12/31,12:34","CharacterSet":0,"Content":"hello"},
{"State":4,"From":"4142","FromType":208,"TimeStamp":"26/12/31,12:34","CharacterSet":2,"Content":"4E"},
{"State":5,"From":"123","FromType":129,"TimeStamp":"26/12/31,12:34","CharacterSet":99,"Content":"raw"},
{"State":2,"From":"123","FromType":129,"TimeStamp":"26/12/31,12:34","CharacterSet":0,"Content":"unsent"},
{"State":3,"From":"123","FromType":129,"TimeStamp":"26/12/31,12:34","CharacterSet":0,"Content":"sent"}
]}]}
EOF
    mail_listener
    run_at 0
    errors 4 'SIM router SMS from Bank at 2026-12-31 12:34: 中'
    grep -F 'from FF at 2026-12-31 12:34: hello' "$S/received"
    grep -F 'from AB at 2026-12-31 12:34: 4E' "$S/received"
    grep -F 'from 123 at 2026-12-31 12:34: raw' "$S/received"
}

@test "收件匣中有缺欄位的資料時通知一次，其他簡訊照寄" {
    sms_setup baseline
    sed -i '2i{},' "$S/inbox"
    mail_listener
    run_at 0
    errors 1 'SIM router SMS from +886 at 2026-12-31 12:34: code 1234 end'
    grep '^<133>.*failed to parse SIM router SMS' "$S/received"
}

@test "簡訊查詢無回應不報解析錯誤，格式異常只通知一次，恢復後再報" {
    sms_setup
    echo SMS_INTERVAL=1 >> "$S/conf"
    rm "$S/inbox"
    run_at 0
    ! grep 'SMS' "$S/syslog.log" || false
    echo '<html>' > "$S/inbox"
    run_at 15
    echo '{"result":"ZCFG_SUCCESS","Object":[{}]}' > "$S/inbox"
    run_at 30
    [ "$(grep -c '^local0.notice failed to parse SIM router SMS' "$S/syslog.log")" -eq 1 ]
    echo '{"result":"ZCFG_SUCCESS","Object":[{"SMS_Inbox":[]}]}' > "$S/inbox"
    run_at 45
    echo '{}' > "$S/inbox"
    run_at 60
    [ "$(grep -c '^local0.notice failed to parse SIM router SMS' "$S/syslog.log")" -eq 2 ]
    calls UserLogout 5
}

@test "找不到 Python 時只記一次通知，仍持續監控" {
    sms_setup
    echo "PYTHON3=$S/missing" >> "$S/conf"
    run_at 0
    run_at 601
    calls UserLogin 0
    [ "$(grep -c '^local0.notice python3 unavailable' "$S/syslog.log")" -eq 1 ]
    echo down > "$S/net"
    run_at 616
    grep -Fx "down_since=$((start + 616))" "$state"
}

@test "每次登入遭拒後存檔失敗或中斷，跨過重試間隔仍最多登入兩次" {
    sms_setup
    echo fail > "$S/login"
    cat >> "$S/conf" <<'END'
curl() {
    command curl "$@" || return 1
    touch "$S/replied"
}
mv() {
    if [[ ${!#} == "$state" && -e $S/replied ]]; then
        if [[ $mode == interrupt ]]; then exit 9; fi
        return 1
    fi
    command mv "$@"
}
END
    for mode in fail interrupt; do
        export mode
        expected=1
        if [[ $mode == interrupt ]]; then expected=9; fi
        rm -f "$state" "$S/install/state/pending-mail"
        : > "$S/curl.log"
        for tick in 0 615 1230 1845; do
            rm -f "$S/replied"
            run run_at "$tick"
            if (( tick < 1230 )); then
                [ "$status" -eq "$expected" ]
            else
                [ "$status" -eq 0 ]
            fi
        done
        calls UserLogin 2
        grep -Fx 'login_fail_count=2' "$state"
        grep -Fx "login_rejected_at=$((start + 1230))" "$state"
        grep -F "login rejected at $(fmt 1230)" "$S/install/state/pending-mail"
    done
}

@test "兩次未知失敗停止後換密碼只再計一次失敗" {
    sms_setup
    echo unknown > "$S/login"
    run_at 0
    run_at 600
    echo changed > "$S/password"
    run_at 615
    run_at 1230
    calls UserLogin 3
    grep -Fx 'login_fail_count=2' "$state"
    grep -Fx "login_rejected_at=$((start + 600))" "$state"
}

@test "狀態中途寫入失敗五次都不登入也不覆蓋原檔" {
    cat >> "$S/conf" <<'END'
printf() {
    [[ $2 != handled ]] || return 1
    builtin printf "$@"
}
END
    echo "down_since=$start" > "$state"
    cp "$state" "$S/original"
    for tick in 75 90 105 120 135; do
        run run_at "$tick"
        cmp "$state" "$S/original"
    done
    calls UserLogin 0
    [ "$(grep -c '^local0.notice .*state' "$S/syslog.log")" -eq 5 ]
}

@test "停止與恢復信追加失敗保留原信，之後各補一次" {
    sms_setup
    echo '{"result":"ZCFG_SUCCESS","Object":[{"SMS_Inbox":[]}]}' > "$S/inbox"
    cat >> "$S/conf" <<'END'
printf() {
    if [[ -f $S/full && $2 == 'SIM router login '* ]]; then return 1; fi
    builtin printf "$@"
}
END
    pending="$S/install/state/pending-mail"
    echo previous > "$pending"
    touch "$S/full"
    echo fail > "$S/login"
    run_at 0
    run_at 15
    grep -Fx "login_rejected_at=$start" "$state"
    calls UserLogin 1
    echo changed > "$S/password"
    echo ok > "$S/login"
    run_at 30
    [ "$(<"$pending")" = previous ]
    rm "$S/full"
    run_at 45
    run_at 60
    [ "$(wc -l < "$pending")" -eq 3 ]
    grep -F "login rejected at $(fmt 0)" "$pending"
    grep -F "working again at $(fmt 30)" "$pending"
}

@test "停止信入列後狀態尚未更新就中斷，重跑沿用原時間去重" {
    cat >> "$S/conf" <<'END'
mv() {
    command mv "$@" || return 1
    if [[ ${!#} == "$pending" && ! -e $S/interrupted ]]; then
        touch "$S/interrupted"
        exit 9
    fi
}
END
    echo fail > "$S/login"
    run_at 0
    run run_at 75
    [ "$status" -eq 9 ]
    run_at 90
    calls UserLogin 1
    [ "$(wc -l < "$S/install/state/pending-mail")" -eq 1 ]
    grep -F "login rejected at $(fmt 75)" "$S/install/state/pending-mail"
}

@test "鎖定不計次，內容變更解除等待，成功清除之前的失敗次數" {
    sms_setup
    echo SMS_INTERVAL=1 >> "$S/conf"
    echo locked > "$S/login"
    run_at 0
    echo changed > "$S/password"
    echo unknown > "$S/login"
    run_at 15
    grep -Fx "login_fail_at=$((start + 15))" "$state"
    echo ROUTER_USER=other >> "$S/conf"
    echo ok > "$S/login"
    run_at 30
    echo forbidden > "$S/login"
    run_at 45
    calls UserLogin 4
    grep -Fx 'login_rejected_hash=' "$state"
    grep -Fx "login_fail_at=$((start + 45))" "$state"
}

@test "停止後改密碼遇忙碌或逾時只立即重試一次" {
    sms_setup
    for reply in timeout 'Duplicated login'; do
        rm -f "$state"
        : > "$S/curl.log"
        echo fail > "$S/login"
        echo old > "$S/password"
        run_at 0
        echo new > "$S/password"
        echo "$reply" > "$S/login"
        run_at 15
        run_at 614
        calls UserLogin 2
        run_at 615
        calls UserLogin 3
    done
}

@test "設定載入後改檔，使用原設定與同一次讀取的密碼，下一輪辨識新設定" {
    sms_setup
    cat >> "$S/conf" <<'END'
if [[ ! -e $S/changed ]]; then
    touch "$S/changed"
    echo ROUTER_USER=new >> "$S/conf"
fi
cat() {
    if [[ $1 == "$S/password" ]]; then
        echo read >> "$S/reads"
    fi
    command cat "$@"
}
END
    echo fail > "$S/login"
    run_at 0
    run_at 15
    calls UserLogin 2
    [ "$(wc -l < "$S/reads")" -eq 2 ]
    grep -F '"Input_Account":"new"' "$S/curl.log"
}

@test "斷線時密碼讀不到會記錄 notice" {
    rm "$S/password"
    run_at 0
    run_at 75
    calls UserLogin 0
    grep '^local0.notice .*password' "$S/syslog.log"
}

@test "外網正常即使沒有斷線時間也清除 unreachable" {
    echo unreachable=1 > "$state"
    echo up > "$S/net"
    run_at 0
    grep -Fx 'unreachable=0' "$state"
}

@test "複製舊信途中失敗時保留完整佇列，下一次補入停止信" {
    cat >> "$S/conf" <<'END'
cat() {
    if [[ $1 == "$pending" && -e $S/full ]]; then
        head -n 1 "$pending"
        return 1
    fi
    command cat "$@"
}
END
    pending="$S/install/state/pending-mail"
    printf 'first\nsecond\n' > "$S/original"
    cp "$S/original" "$pending"
    touch "$S/full"
    echo fail > "$S/login"
    run_at 0
    run_at 75
    cmp "$S/original" "$pending"
    rm "$S/full"
    run_at 90
    calls UserLogin 1
    [ "$(wc -l < "$pending")" -eq 3 ]
    grep -F "login rejected at $(fmt 75)" "$pending"
}

@test "讀完密碼立刻換檔，停止摘要只對應實際送出的密碼" {
    cat >> "$S/conf" <<'END'
sha256sum() {
    command sha256sum "$@" || return 1
    if [[ /dev/stdin -ef $S/password ]]; then echo replaced > "$S/password"; fi
}
cat() {
    command cat "$@" || return 1
    if [[ $1 == "$S/password" ]]; then echo replaced > "$S/password"; fi
}
END
    original=$(printf %s 'dummy password!' | base64)
    expected=$({ sha256sum < "$S/conf"; sha256sum < "$S/password"; } | sha256sum)
    echo fail > "$S/login"
    run_at 0
    run_at 75
    grep -F "\"Input_Passwd\":\"$original\"" "$S/curl.log"
    grep -Fx "login_rejected_hash=${expected%% *}" "$state"
    run_at 90
    run_at 105
    calls UserLogin 2
    grep -F "\"Input_Passwd\":\"$(printf %s replaced | base64)\"" "$S/curl.log"
}

@test "login-test 回傳登入結果，只在成功時登出，不碰監控狀態" {
    mkdir "$S/install/state/lock"
    echo original > "$state"
    echo keep > "$S/install/state/cookies"
    cp -a "$S/install/state" "$S/before"
    expected=0
    for result in ok timeout fail locked unknown; do
        echo "$result" > "$S/login"
        : > "$S/curl.log"
        run bash "$script" login-test "$S/conf"
        [ "$status" -eq "$expected" ]
        [ "$(grep -c UserLogin "$S/curl.log")" -eq 1 ]
        if [ "$expected" -eq 0 ]; then
            grep -F UserLogout "$S/curl.log"
        else
            ! grep -F UserLogout "$S/curl.log" || false
        fi
        diff -r "$S/before" "$S/install/state"
        [ ! -e "$S/ping.log" ]
        [ ! -s "$S/syslog.log" ]
        [ ! -e "$events" ]
        expected=$((expected + 1))
    done
}
