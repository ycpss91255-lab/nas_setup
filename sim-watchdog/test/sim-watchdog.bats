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
    cat > "$S/conf" <<EOF
INSTALL_DIR=$S/install
ROUTER_URL=https://192.0.2.1
ROUTER_USER=admin
ROUTER_PASSWORD_FILE=$S/password
PING_TARGETS="1.1.1.1 8.8.8.8"
DNS_SERVER=9.9.9.9
DNS_NAME=example.test
SYSLOG_HOST=
SYSLOG_PORT=514
OUTAGE_DIR=$S/outage
CHECK_INTERVAL=15
CHECKS_PER_RUN=1
DOWN_SECONDS=75
VERIFY_SECONDS=300
MAX_ATTEMPTS_PER_HOUR=3
RECOVER_CHECKS=2
LOGIN_RETRY_MINUTES=10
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
        case $(<"$S/login") in
            ok) echo '{"result":"ZCFG_SUCCESS","sessionkey":"42"}' ;;
            timeout) exit 28 ;;
            *) echo '{"result":"ZCFG_FAILURE"}' ;;
        esac ;;
    */cgi-bin/DAL\?oid=*)
        if [[ -e $S/slow ]]; then command -p sleep 3; fi
        printf '{"oid":"%s"}\n' "${url##*=}" ;;
    */cgi-bin/Log\?action=GET_LOG\&oid=RDM_OID_LOG_CLASSIFY\&iid=\[1,0,0,0,0,0\])
        if [[ -e $S/slow ]]; then command -p sleep 3; fi
        echo '{"log":"system"}' ;;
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
    chmod +x "$S"/bin/*
}

teardown() { rm -rf "$S"; }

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

errors() {
    [ "$(grep -c '^local0.err ' "$S/syslog.log")" -eq "$1" ]
    if [ "$#" -gt 1 ]; then
        grep -Fx "local0.err $2" "$S/syslog.log"
    fi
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

@test "ping 與 dig 很慢時，兩次檢查開始相隔不超過 20 秒" {
    sed -i 's/^CHECKS_PER_RUN=.*/CHECKS_PER_RUN=2/' "$S/conf"
    cat > "$S/bin/ping" <<'EOF'
#!/bin/bash
[[ ${!#} == 192.0.2.1 ]] && exit 0
[[ ${!#} == 1.1.1.1 ]] && date +%s >> "$S/check-start.log"
command -p sleep 3
exit 1
EOF
    cat > "$S/bin/dig" <<'EOF'
#!/bin/bash
command -p sleep 3
exit 1
EOF
    run_at 0
    mapfile -t starts < "$S/check-start.log"
    mapfile -t waits < "$S/sleep.log"
    [ "${#starts[@]}" -eq 2 ]
    [ "${#waits[@]}" -eq 1 ]
    gap=$((starts[1] - starts[0] + waits[0]))
    [ "$gap" -le 20 ]
}

@test "重開後恢復，連續兩次正常才寄一封信，含發生、恢復時間與處理次數" {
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

@test "一次事件只寄 1 封：登入被拒、多次重開、達上限與中途短暫恢復都不寄信" {
    echo fail > "$S/login"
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

@test "登入被拒滿 10 分鐘才重試" {
    echo fail > "$S/login"
    through 660
    calls UserLogin 1
    through 675
    calls UserLogin 2
    calls Reboot 0
    errors 0
}

@test "路由器一開始就 ping 不到，不登入、不重開，只記錄一次，恢復也不寄信" {
    touch "$S/router-down"
    through 300
    calls UserLogin 0
    calls Reboot 0
    [ "$(grep -c 'SIM router unreachable from NAS, skipping recovery' "$S/syslog.log")" -eq 1 ]
    rm "$S/router-down"
    echo up > "$S/net"
    through 330
    errors 0
}

@test "路由器重新可達時從頭計時，開機中恢復不重開也不寄信" {
    touch "$S/router-down"
    through 90
    rm "$S/router-down"
    through 105
    calls UserLogin 0
    calls Reboot 0
    echo up > "$S/net"
    through 135
    calls Reboot 0
    errors 0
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
    run_at 0
    grep -Fx "down_since=$start" "$state"
    calls UserLogin 0
    calls Reboot 0
}

@test "上次執行超過 180 秒，已成立的事件保留開始時間與處理次數" {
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

@test "所有 ping 失敗但 dig 有 IPv4 回應，維持連線" {
    echo up > "$S/net"
    touch "$S/ping-fail"
    run_at 0
    grep -Fx -- '-c 1 -W 3 1.1.1.1' "$S/ping.log"
    grep -Fx -- '-c 1 -W 3 8.8.8.8' "$S/ping.log"
    grep -Fx '@9.9.9.9 +time=3 +tries=1 +short A example.test' "$S/dig.log"
    grep -Fx "last_tick=$start" "$state"
    [ "$(sed -n 's/^down_since=//p' "$state")" = '' ]
    [ ! -s "$S/curl.log" ]
    errors 0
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
