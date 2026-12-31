#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"
    export S SW_PATH="$S/bin:$PATH" TZ=UTC
    script="$BATS_TEST_DIRNAME/../sim-watchdog.sh"
    state="$S/install/state/state"
    start=1800000000
    minute=0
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
DOWN_MINUTES=10
VERIFY_MINUTES=5
REBOOT_INTERVAL_MINUTES=60
LOGIN_RETRY_MINUTES=10
EOF
    cat > "$S/bin/ping" <<'EOF'
#!/bin/bash
echo "$*" >> "$S/ping.log"
[[ $(<"$S/net") == up && ! -e $S/ping-fail ]]
EOF
    cat > "$S/bin/dig" <<'EOF'
#!/bin/bash
echo "$*" >> "$S/dig.log"
[[ $(<"$S/net") == up ]] || exit 1
echo 192.0.2.4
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
        if [[ $(<"$S/login") == ok ]]; then
            echo '{"result":"ZCFG_SUCCESS","sessionkey":"42"}'
        else
            echo '{"result":"ZCFG_FAILURE"}'
        fi ;;
    */cgi-bin/DAL\?oid=*) printf '{"oid":"%s"}\n' "${url##*=}" ;;
    */cgi-bin/Log\?action=GET_LOG\&oid=RDM_OID_LOG_CLASSIFY\&iid=\[1,0,0,0,0,0\]) echo '{"log":"system"}' ;;
    */cgi-bin/Log\?action=GET_LOG\&oid=RDM_OID_LOG_CLASSIFY\&iid=\[2,0,0,0,0,0\]) echo '{"log":"security"}' ;;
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

through() {
    while (( minute <= $1 )); do
        SW_NOW=$((start + minute * 60)) bash "$script" run "$S/conf" </dev/null
        minute=$((minute + 1))
    done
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

@test "斷線第 9 分鐘恢復，不登入、不重開、不告警" {
    through 8
    grep -Fx "down_since=$start" "$state"
    echo up > "$S/net"
    through 9
    calls UserLogin 0
    calls Reboot 0
    errors 0
    grep -Fx 'local0.notice uplink recovered after 9 min, no reboot needed' "$S/syslog.log"
}

@test "滿 10 分鐘先存七份資料並寫入狀態，再重開一次" {
    through 9
    [ ! -s "$S/curl.log" ]
    through 10
    calls UserLogin 1
    calls Reboot 1
    errors 0
    now=$((start + 600))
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
    grep -Fx "last_reboot=$now" "$S/state-at-reboot"
    grep -Fx "reboot_at=$now" "$S/state-at-reboot"
    grep -Fx 'rebooted=1' "$S/state-at-reboot"
    grep -Fx "last_reboot=$now" "$state"
}

@test "重開後恢復只送一次恢復告警" {
    through 10
    calls Reboot 1
    errors 0
    echo up > "$S/net"
    through 13
    errors 1 'Lab uplink was down for 11 min, SIM router was rebooted and the uplink has recovered.'
}

@test "重開後滿 5 分鐘未恢復就停止，持續斷線超過一小時也不再重開或告警" {
    through 14
    calls Reboot 1
    errors 0
    through 15
    errors 1 'Lab uplink has been down for 15 min, SIM router was rebooted but the uplink has not recovered; automatic reboot stopped.'
    grep -Fx 'locked=1' "$state"
    through 75
    calls Reboot 1
    errors 1
}

@test "一小時內再次斷線滿 10 分鐘只告警一次，不重開" {
    through 10
    calls Reboot 1
    echo up > "$S/net"
    through 11
    : > "$S/syslog.log"
    echo down > "$S/net"
    through 21
    errors 0
    through 22
    errors 1 'Lab uplink has been down for 10 min, SIM router was not rebooted because it was already rebooted within the last 60 min.'
    through 26
    calls Reboot 1
    errors 1
}

@test "登入失敗只告警一次，滿 10 分鐘才重試" {
    echo fail > "$S/login"
    through 10
    errors 1 'Lab uplink has been down for 10 min, SIM router login failed so it was not rebooted.'
    through 19
    calls UserLogin 1
    through 20
    calls UserLogin 2
    calls Reboot 0
    errors 1
}

@test "上次執行超過 180 秒，重新計算斷線時間" {
    printf 'last_tick=%s\ndown_since=%s\n' "$((start - 181))" "$((start - 7200))" > "$state"
    through 0
    grep -Fx "down_since=$start" "$state"
    calls UserLogin 0
    calls Reboot 0
}

@test "重開 POST 逾時仍驗證 5 分鐘，不重送" {
    echo timeout > "$S/reboot"
    through 10
    calls Reboot 1
    grep -Fx "reboot_at=$((start + 600))" "$state"
    through 14
    errors 0
    through 15
    errors 1 'Lab uplink has been down for 15 min, SIM router was rebooted but the uplink has not recovered; automatic reboot stopped.'
    calls Reboot 1
}

@test "所有 ping 失敗但 dig 有 IPv4 回應，維持連線" {
    echo up > "$S/net"
    touch "$S/ping-fail"
    through 0
    grep -Fx -- '-c 1 -W 3 1.1.1.1' "$S/ping.log"
    grep -Fx -- '-c 1 -W 3 8.8.8.8' "$S/ping.log"
    grep -Fx '@9.9.9.9 +time=3 +tries=1 +short A example.test' "$S/dig.log"
    grep -Fx "last_tick=$start" "$state"
    [ "$(sed -n 's/^down_since=//p' "$state")" = '' ]
    [ ! -s "$S/curl.log" ]
    errors 0
}

@test "登入密碼只透過 stdin 傳送，curl 參數不含明文或編碼" {
    through 10
    calls UserLogin 1
    password=$(cat "$S/password")
    encoded=$(printf %s "$password" | base64)
    grep '^argv ' "$S/curl.log" > "$S/args"
    grep -F -- '--data @-' "$S/args"
    grep '^stdin ' "$S/curl.log" | grep -F "\"Input_Passwd\":\"$encoded\""
    [ "$(grep -Fc -e "$password" -e "$encoded" "$S/args")" -eq 0 ]
}
