#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
BUSYBOX=busybox:1.37@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
PFX="lftest-$$"
export INCLUDE_PROJECTS="$PFX-dns $PFX-zabbix"
dc() { docker compose --project-directory . -f ../compose.yaml -f compose.test.yaml "$@"; }
SOURCES=()
cleanup() {
    docker rm -f "$PFX-hostcheck" >/dev/null 2>&1 || true
    [ "${#SOURCES[@]}" -eq 0 ] || docker rm -f "${SOURCES[@]}" >/dev/null 2>&1 || true
    dc down -v >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 1' INT TERM

FAILED=0
check() {
    if [ "$2" = "$3" ]; then
        echo "ok      $1"
    else
        echo "not ok  $1"
        echo "        預期:$2"
        echo "        實際:$3"
        FAILED=1
    fi
}

source_container() {
    local name="$PFX-$1" project="$PFX-$2"
    shift 2
    SOURCES+=("$name")
    docker run -d --rm --name "$name" --label "com.docker.compose.project=$project" "$BUSYBOX" \
        sh -c 'for l in "$@"; do case "$l" in E:*) echo "${l#E:}" >&2 ;; *) echo "$l" ;; esac; done; exec sleep 3600' sh "$@" >/dev/null
}

received() { dc exec -T receiver cat /data/raw.log 2>/dev/null || true; }
line_of() { received | tr -d '\r' | grep -a -- "$1" || true; }
count_of() { line_of "$1" | grep -c . || true; }
HDR='<\([0-9]*\)>\([A-Z][a-z][a-z] [ 0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9]\) \([^ ]*\) \([^ :]*\): '
field_of() { line_of "$1" | head -n1 | sed -n "s/^${HDR}.*\$/\\$2/p"; }
pri_of() { field_of "$1" 1; }
time_of() { field_of "$1" 2; }
host_of() { field_of "$1" 3; }
app_of() { field_of "$1" 4; }
local_time_ok() {
    local t now
    t="$(date -d "$(time_of "$1")" +%s 2>/dev/null)" || { echo no; return; }
    now="$(date +%s)"
    [ $((now - t)) -lt 600 ] && [ $((t - now)) -lt 600 ] && echo yes || echo no
}
wait_for() {
    for _ in $(seq 1 90); do
        local missing=0 m
        for m in "$@"; do
            [ "$(count_of "$m")" -ge 1 ] || missing=1
        done
        [ "$missing" -eq 0 ] && return 0
        sleep 1
    done
    return 1
}
running() { docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null || echo false; }

FB_IMAGE="$(sed -n 's/^ *image: *//p' ../compose.yaml)"
start_with_host() {
    local rc=0 out
    docker rm -f "$PFX-hostcheck" >/dev/null 2>&1 || true
    out="$(timeout 10 docker run --rm --name "$PFX-hostcheck" --network none \
        -e "SYSLOG_HOST=$1" -e SYSLOG_PORT=514 -e BUFFER_LIMIT=500M -e INCLUDE_PROJECTS=dns \
        -v "$PWD/../fluent-bit.yaml:/fluent-bit/conf/fluent-bit.yaml:ro" \
        -v "$PWD/../docker-meta.lua:/fluent-bit/conf/docker-meta.lua:ro" \
        "$FB_IMAGE" /fluent-bit/bin/fluent-bit -c /fluent-bit/conf/fluent-bit.yaml 2>&1)" || rc=$?
    echo "$rc $(grep -aqF -- "$2" <<<"$out" && echo yes || echo no)"
}
check "compose.yaml 的 SYSLOG_HOST 是空的佔位值" '${SYSLOG_HOST:-}' "$(sed -n 's/^ *SYSLOG_HOST: *//p' ../compose.yaml)"
check "SYSLOG_HOST 是區網 IP 時轉送容器照常執行" "124 no" "$(start_with_host 192.0.2.1 'SYSLOG_HOST')"
check "SYSLOG_HOST 沒填時轉送容器停下" "255 yes" "$(start_with_host '' '缺少環境變數 SYSLOG_HOST')"
for h in 127.0.0.1 127.0.1.1 localhost LOCALHOST localhost.localdomain localhost6 ip6-localhost ::1 0::1 0:0:0:0:0:0:0:1 ::ffff:127.0.0.1 ::ffff:7f00:1 0.0.0.0 :: 0 2130706433 0x7f000001 0177.0.0.1; do
    check "SYSLOG_HOST=$h 時轉送容器停下" "255 yes" "$(start_with_host "$h" "SYSLOG_HOST 不能是本機位址($h)")"
done

dc up -d --no-deps forwarder >/dev/null 2>&1 || { dc up -d --no-deps forwarder; exit 1; }
sleep 3

source_container dns dns \
    "[INFO] plugin/reload: Running configuration SHA512 = MARK-DNS-INFO" \
    "E:[ERROR] plugin/errors: 2 MARK-DNS-QUERY. A: read udp 192.0.2.9:40000->192.0.2.1:53: i/o timeout" \
    "E:[ERROR] Restart failed: MARK-DNS-ERR"
source_container db zabbix \
    "E:2026-12-23 08:44:44.000 UTC [27] LOG:  checkpoint starting: time MARK-PG-LOG" \
    "E:2026-12-23 08:44:44.000 UTC [30] ERROR:  relation MARK-PG-ERR does not exist" \
    "E:2026-12-23 08:44:44.000 UTC [31] FATAL:  terminating connection MARK-PG-FATAL" \
    "E:2026-12-23 08:44:44.000 UTC [32] WARNING:  MARK-PG-WARN"
source_container web zabbix \
    "E:2026/12/23 08:44:44 [error] 25#25: *1 connect() failed MARK-NGX-ERR" \
    "E:2026/12/23 08:44:44 [warn] 25#25: MARK-NGX-WARN" \
    "E:2026/12/23 08:44:44 [notice] 25#25: MARK-NGX-NOTICE" \
    "E:[23-Dec-2026 08:44:44] NOTICE: fpm is running MARK-FPM-NOTICE" \
    "E:Some routine text on stderr MARK-STDERR-PLAIN"
source_container server zabbix \
    "   123:20261223:084444.000 server #1 started MARK-ZBX-INFO" \
    "   123:20261223:084444.000 cannot send list of active checks: error MARK-ZBX-WORD" \
    "time=2026-12-23T08:44:44Z level=error msg=MARK-KV-ERR" \
    '{"level":"error","msg":"MARK-JSON-ERR"}' \
    "level=warning msg=MARK-KV-WARN"
source_container access zabbix \
    '192.0.2.9 - - [23/Dec/2026:08:44:44 +0000] "GET /[EMERG]/MARK-URL-EMERG HTTP/1.1" 404 153 "-" "curl"' \
    '192.0.2.9 - - [23/Dec/2026:08:44:44 +0000] "GET /x?level=error&m=MARK-URL-LEVEL HTTP/1.1" 200 15 "-" "curl"' \
    '192.0.2.9 - - [23/Dec/2026:08:44:44 +0000] "GET /MARK-UA-FATAL HTTP/1.1" 200 15 "-" "FATAL: x"' \
    'E:2026/12/23 08:44:44 [error] 25#25: *3 open() "/usr/share/nginx/html/MARK-NGX-404" failed (2: No such file or directory), client: 192.0.2.9' \
    'E:2026/12/23 08:44:44 [error] 25#25: *4 access forbidden by rule, client: 192.0.2.9, request: "GET /MARK-NGX-FORBIDDEN HTTP/1.1"'
source_container provision zabbix \
    "2026-12-23 08:44:44 error: connection refused MARK-PY-ERR" \
    "2026-12-23 08:44:44 provision failed: someone: MARK-PY-FAILED" \
    "E:error: MARK-PY-DIE" \
    "E:Traceback (most recent call last):" \
    "   123:20261223:084444.000 got [ERROR] in the middle MARK-MID-ERR" \
    "   123:20261223:084444.000 NO_ERROR: MARK-NO-ERROR"
source_container wifi wifi "E:[ERROR] MARK-EXCLUDED"

check "接收端沒開時來源容器照常啟動" "true true true true true" \
    "$(running "$PFX-dns") $(running "$PFX-db") $(running "$PFX-web") $(running "$PFX-server") $(running "$PFX-wifi")"
check "接收端沒開時轉送容器仍在執行" true "$(running nas-setup-log-forwarder-test)"
check "轉送容器不保留 capabilities" "[ALL]" "$(docker inspect -f '{{.HostConfig.CapDrop}}' nas-setup-log-forwarder-test)"
check "轉送容器禁止提權" yes "$(docker inspect -f '{{.HostConfig.SecurityOpt}}' nas-setup-log-forwarder-test | grep -q 'no-new-privileges' && echo yes || echo no)"
check "轉送容器有記憶體上限" 134217728 "$(docker inspect -f '{{.HostConfig.Memory}}' nas-setup-log-forwarder-test)"
check "轉送容器有程序數上限" yes "$([ "$(docker inspect -f '{{.HostConfig.PidsLimit}}' nas-setup-log-forwarder-test)" -gt 0 ] 2>/dev/null && echo yes || echo no)"
sleep 8

dc up -d receiver >/dev/null 2>&1
ALL=(MARK-DNS-INFO MARK-DNS-QUERY MARK-DNS-ERR MARK-PG-LOG MARK-PG-ERR MARK-PG-FATAL MARK-PG-WARN
     MARK-NGX-ERR MARK-NGX-WARN MARK-NGX-NOTICE MARK-FPM-NOTICE MARK-STDERR-PLAIN
     MARK-ZBX-INFO MARK-ZBX-WORD MARK-KV-ERR MARK-JSON-ERR MARK-KV-WARN
     MARK-URL-EMERG MARK-URL-LEVEL MARK-UA-FATAL MARK-NGX-404 MARK-NGX-FORBIDDEN
     MARK-PY-ERR MARK-PY-FAILED MARK-PY-DIE "Traceback (most recent call last):" MARK-MID-ERR MARK-NO-ERROR)
check "接收端恢復後補送暫存的紀錄" yes "$(wait_for "${ALL[@]}" && echo yes || echo no)"
sleep 3

declare -A WANT=(
    [MARK-DNS-INFO]=30 [MARK-DNS-QUERY]=28 [MARK-DNS-ERR]=28
    [MARK-PG-LOG]=30 [MARK-PG-ERR]=28 [MARK-PG-FATAL]=28 [MARK-PG-WARN]=28
    [MARK-NGX-ERR]=28 [MARK-NGX-WARN]=28 [MARK-NGX-NOTICE]=29 [MARK-FPM-NOTICE]=29 [MARK-STDERR-PLAIN]=30
    [MARK-ZBX-INFO]=30 [MARK-ZBX-WORD]=30 [MARK-KV-ERR]=28 [MARK-JSON-ERR]=28 [MARK-KV-WARN]=28
    [MARK-URL-EMERG]=30 [MARK-URL-LEVEL]=30 [MARK-UA-FATAL]=30 [MARK-NGX-404]=28 [MARK-NGX-FORBIDDEN]=28
    [MARK-PY-ERR]=28 [MARK-PY-FAILED]=28 [MARK-PY-DIE]=28 ["Traceback (most recent call last):"]=28 [MARK-MID-ERR]=30 [MARK-NO-ERROR]=30
)
for m in "${ALL[@]}"; do
    check "等級 $m" "${WANT[$m]}" "$(pri_of "$m")"
    check "只送一次 $m" 1 "$(count_of "$m")"
done
check "主機名稱是容器名稱" "$PFX-db" "$(host_of MARK-PG-ERR)"
check "程式名稱也是容器名稱" "$PFX-db" "$(app_of MARK-PG-ERR)"
check "主機名稱是容器名稱(DNS)" "$PFX-dns" "$(host_of MARK-DNS-INFO)"
check "時間是本機時間(和其他節點一樣),不是 UTC" yes "$(local_time_ok MARK-PG-ERR)"
check "時間是本機時間(DNS)" yes "$(local_time_ok MARK-DNS-INFO)"
check "訊息沒有 UTF-8 BOM" 0 "$(received | grep -ac $'\xef\xbb\xbf' || true)"
check "訊息直接接在「容器名稱: 」之後" yes "$(line_of MARK-DNS-INFO | grep -q " $PFX-dns $PFX-dns: \\[INFO\\] plugin/reload" && echo yes || echo no)"
check "訊息不帶結尾換行或 JSON" yes "$(line_of MARK-DNS-INFO | grep -q 'SHA512 = MARK-DNS-INFO$' && echo yes || echo no)"
check "不在名單的專案不轉送" 0 "$(count_of MARK-EXCLUDED)"
check "不轉送自己的紀錄" 0 "$(received | grep -ac ' nas-setup-log-forwarder-test ' || true)"

router_send() {
    local ip="$1"
    shift
    docker run --rm --network nas-setup-log-forwarder-test_lab --ip "$ip" "$BUSYBOX" \
        sh -c 'for l in "$@"; do printf "%s" "$l" | nc -u -w1 192.0.2.2 5514; done' sh "$@" >/dev/null 2>&1
}
router_send 192.0.2.3 \
    "<8>Dec 29 11:44:19 GT-TEST httpd: MARK-RTR-EMERG" \
    "<11>Dec 29 11:44:19 GT-TEST rc_service: MARK-RTR-ERR" \
    "<10>Dec 29 11:44:19 GT-TEST rc_service: MARK-RTR-CRIT" \
    "<13>Dec 29 11:44:19 GT-TEST kernel: MARK-RTR-KERN" \
    "<8>Dec 29 11:44:19 GT-TEST dnsmasq[123]: MARK-RTR-PID" \
    "<8>Dec 29 11:44:19 GT-TEST httpd: MARK-RTR-CTRL"$'\x1b'"[0m tail" \
    "<8>Dec 29 11:44:19 GT-TEST ubinfo: MARK-RTR-NL first"$'\n'"second line"
router_send 192.0.2.5 \
    "Dec 31 20:53:39 user.info zHttpd: Account: User 'x' : logout" \
    "Dec 31 09:42:10 kern.notice ZTR69: Attached to schema shared memory" \
    "Dec 31 09:42:10 user.debug CM: libtrm_init." \
    "Dec 31 09:42:10 local7.warn CM: MARK-SIM-WARN" \
    "Dec 31 09:42:10 daemon.err CM: MARK-SIM-ERR" \
    "Dec 31 09:42:10 user.emerg CM: MARK-SIM-EMERG" \
    "Dec 31 09:42:10 kern.unknown CM: MARK-SIM-UNKNOWN" \
    "<13>Dec 31 09:42:10 original CM[42]: MARK-SIM-NAME"
router_send 192.0.2.3 \
    "Dec 31 09:42:10 user.info CM: MARK-SIM-DEFAULT" \
    "<13>Dec 31 09:42:10 kern.debug CM: MARK-SIM-PRI" \
    "<13>Dec 31 09:42:10 gateway.lan CM: MARK-RTR-DOTTED"
router_send 192.0.2.4 "<11>Dec 29 11:44:19 GT-TEST httpd: MARK-RTR-SPOOF"
check "路由器的紀錄有送到" yes "$(wait_for MARK-RTR-EMERG MARK-RTR-ERR MARK-RTR-CRIT MARK-RTR-KERN MARK-RTR-PID MARK-RTR-CTRL MARK-RTR-NL && echo yes || echo no)"
check "路由器 user.emerg(ASUS 預設等級)改成 user.info" 14 "$(pri_of MARK-RTR-EMERG)"
check "路由器 user.err 降成 user.warning" 12 "$(pri_of MARK-RTR-ERR)"
check "路由器 user.crit 降成 user.warning" 12 "$(pri_of MARK-RTR-CRIT)"
check "路由器 user.notice 照原樣" 13 "$(pri_of MARK-RTR-KERN)"
check "路由器紀錄的主機名稱照原樣" GT-TEST "$(host_of MARK-RTR-EMERG)"
check "路由器紀錄的程式名稱照原樣" httpd "$(app_of MARK-RTR-EMERG)"
check "程式名稱去掉 PID" dnsmasq "$(app_of MARK-RTR-PID)"
check "路由器紀錄的時間是本機時間" yes "$(local_time_ok MARK-RTR-EMERG)"
check "路由器紀錄的控制字元換成空白" yes "$(line_of MARK-RTR-CTRL | grep -q 'MARK-RTR-CTRL \[0m tail$' && echo yes || echo no)"
check "路由器紀錄只送一次" 1 "$(count_of MARK-RTR-EMERG)"
check "路由器多行訊息合成一行送出" yes "$(line_of MARK-RTR-NL | grep -q 'MARK-RTR-NL first second line$' && echo yes || echo no)"
check "路由器多行訊息的等級也改成 Info" 14 "$(pri_of MARK-RTR-NL)"
check "SIM 路由器的紀錄有送到" yes "$(wait_for "Account: User 'x' : logout" "Attached to schema shared memory" libtrm_init MARK-SIM-WARN MARK-SIM-ERR MARK-SIM-EMERG MARK-SIM-UNKNOWN MARK-SIM-NAME MARK-SIM-DEFAULT MARK-SIM-PRI MARK-RTR-DOTTED && echo yes || echo no)"
check "SIM 登出訊息保留帳號和程式名稱" "14 sim-1 zHttpd" "$(pri_of "Account: User 'x' : logout") $(host_of logout) $(app_of logout)"
check "SIM 核心通知保留設施和等級" "5 ZTR69" "$(pri_of 'Attached to schema shared memory') $(app_of 'Attached to schema shared memory')"
check "SIM 除錯訊息保留等級" "15 CM" "$(pri_of libtrm_init) $(app_of libtrm_init)"
check "SIM 的 warn、err、emerg 都以 Warning 送出" "188 28 12" "$(pri_of MARK-SIM-WARN) $(pri_of MARK-SIM-ERR) $(pri_of MARK-SIM-EMERG)"
check "SIM 等級不明時用 user.info" 14 "$(pri_of MARK-SIM-UNKNOWN)"
check "指定名稱取代封包的主機名稱" sim-1 "$(host_of MARK-SIM-NAME)"
check "沒有主機名稱也沒有指定名稱時用 router" router "$(host_of MARK-SIM-DEFAULT)"
check "同時有 PRI 和文字等級時採用 PRI" "13 router" "$(pri_of MARK-SIM-PRI) $(host_of MARK-SIM-PRI)"
check "保留帶點的主機名稱" gateway.lan "$(host_of MARK-RTR-DOTTED)"
sleep 3
check "不是 ROUTER_IP 送來的紀錄不轉送" 0 "$(count_of MARK-RTR-SPOOF)"

source_container dns2 dns "[INFO] MARK-LATE-CONTAINER"
check "轉送容器啟動後才建立的容器也會送" yes "$(wait_for MARK-LATE-CONTAINER && echo yes || echo no)"

dc restart forwarder >/dev/null 2>&1
sleep 8
source_container dns3 dns "[INFO] MARK-AFTER-RESTART"
check "轉送容器重啟後繼續送" yes "$(wait_for MARK-AFTER-RESTART && echo yes || echo no)"
check "轉送容器重啟後不重送舊紀錄" 1 "$(count_of MARK-DNS-INFO)"

dc stop receiver >/dev/null 2>&1
source_container dns4 dns "E:[ERROR] MARK-WHILE-DOWN"
sleep 5
dc restart forwarder >/dev/null 2>&1
sleep 5
check "接收端停止、轉送容器重啟時來源容器照常" true "$(running "$PFX-dns4")"
dc start receiver >/dev/null 2>&1
check "接收端停止期間的紀錄在轉送容器重啟後仍補送" yes "$(wait_for MARK-WHILE-DOWN && echo yes || echo no)"
sleep 3
check "補送只送一次" 1 "$(count_of MARK-WHILE-DOWN)"
check "補送的等級" 28 "$(pri_of MARK-WHILE-DOWN)"

exit "$FAILED"
