#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
BUSYBOX=busybox:1.37@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
PFX="lftest-${LF_TEST_ID:-$$-$RANDOM}"
DOCKER_ROOT="$(docker info -f '{{.DockerRootDir}}')"
export PFX DOCKER_ROOT
export INCLUDE_PROJECTS="$PFX-dns $PFX-zabbix"
dc() { docker compose -p "$PFX" --project-directory . -f ../compose.yaml -f compose.test.yaml "$@"; }
SOURCES=()
cleanup() {
    docker rm -f "$PFX-hostcheck" >/dev/null 2>&1 || true
    [ "${#SOURCES[@]}" -eq 0 ] || docker rm -f "${SOURCES[@]}" >/dev/null 2>&1 || true
    dc down -v >/dev/null 2>&1 || true
    docker network rm "$PFX-lab" >/dev/null 2>&1 || true
}

trap cleanup EXIT
trap 'exit 1' INT TERM

blocks=(192.0.2 198.51.100 203.0.113)
start="${LF_TEST_NET:-$((RANDOM % 48))}"
for ((i=0; i<48; i++)); do
    n=$(((start + i) % 48))
    block=${blocks[n / 16]}
    base=$((n % 16 * 16))
    if error="$(docker network create --subnet "$block.$base/28" --gateway "$block.$((base + 14))" "$PFX-lab" 2>&1)"; then
        break
    fi
    if ((i == 47)) || ! grep -Eqi 'overlap|already allocated|conflicts with' <<<"$error"; then
        echo "$error" >&2
        exit 1
    fi
done
export RECEIVER_IP="$block.$((base + 1))"
export FORWARDER_IP="$block.$((base + 2))"
export ROUTER_IP="$block.$((base + 3))"
export SPOOF_IP="$block.$((base + 4))"
export SIM_IP="$block.$((base + 5))"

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
    docker run -d --rm --name "$name" --label "com.docker.compose.project=$project" \
        --label "com.docker.compose.service=${name#"$PFX-"}" "$BUSYBOX" \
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
    $'\033[1;31mERROR:\033[0m MARK-ANSI' \
    "2026-12-23 08:44:44+08 ERROR: MARK-TZ-EAST" \
    "2026-12-23 08:44:44 -05 NOTICE: MARK-TZ-WEST" \
    "[2026-12-23 08:44:44] ERROR: MARK-BRACKET" \
    "[2026/12/23T08:44:44.123] DEBUG: MARK-SLASH" \
    "Dec  3 08:44:44 nas app[42]: ERROR: MARK-SYS-PID" \
    "Jan 23 08:44:44 nas app: NOTICE: MARK-SYS-APP" \
    "Foo 23 08:44:44 nas app: ERROR: MARK-SYS-MONTH" \
    "[27] Dec 23 08:44:44 nas app: ERROR: MARK-SYS-MID" \
    "panic: MARK-PANIC" \
    "Fatal error: MARK-FATAL" \
    "PHP Fatal error: MARK-PHP" \
    "ERROR MARK-BARE" \
    "I1223 08:44:44.123456 MARK-KLOG-I" \
    "W1223 08:44:44.123456 MARK-KLOG-W" \
    "E1223 08:44:44.123456 MARK-KLOG-E" \
    "F1223 08:44:44.123456 MARK-KLOG-F" \
    '{"req":{"level":"error"},"level":"info","msg":"MARK-JSON-INNER"}' \
    '{"msg":"x \"level\":\"error\" MARK-JSON-TEXT","level":"info"}' \
    '{"msg":"MARK-JSON-OUTER","req":{"level":"info"},"level" : "error"}' \
    '{"req":{"level":"error"},"msg":"MARK-JSON-ONLY"}' \
    '{"req":[{"level":"error"}],"level":"debug","msg":"MARK-JSON-ARRAY"}' \
    '{"msg":"MARK-JSON-CUT","req":{"level":"error"},"level":"err' \
    'msg="a level=error b" level=info tag=MARK-KV-TEXT' \
    'msg="a level=info b MARK-KV-OUTER" level=error' \
    'msg="a \" level=error b" level="notice" tag=MARK-KV-ESC' \
    'msg="MARK-KV-CUT level=error more' \
    'msg=two words level=debug tag=MARK-KV-LOOSE' \
    'time=2026-12-23T08:44:44Z retry failed level=error tag=MARK-KV-TIME' \
    'time="2026-12-23T08:44:44Z" ERROR: MARK-KV-QTIME' \
    'level=error, msg=MARK-KV-COMMA' \
    'time=t ERROR: invalid level=info MARK-KV-MARKED' \
    'Dec  3 08:44:44 host app: time=t retry failed level=error tag=MARK-KV-SYSLOG' \
    "WARN something MARK-WARN" \
    "CRIT something MARK-CRIT" \
    "CRIT ERROR: MARK-KEEP-CRIT" \
    "GET ERROR: MARK-KEEP-GET" \
    "2026-12-23 08:44:44 WARN ERROR: MARK-KEEP-WARN" \
    "level=error - x [y MARK-ACCESS-KV" \
    "ERROR: - x [y] MARK-ACCESS-ERR" \
    "RETRY failed: MARK-RETRY" \
    "upload failed: MARK-UPLOAD" \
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
LONG="$(printf '%09000d' 0)"
PG='2026-12-23 08:44:44.000 UTC [27] LOG: '
ZBX='   123:20261223:084444.000'
AT='- - [23/Dec/2026:08:44:44 +0000]'
UA='"http://192.0.2.5/zabbix.php?action=dashboard.view" "Mozilla/5.0"'
access() { echo "192.0.2.9 $AT \"$1 HTTP/1.1\" $2 $3 $UA"; }
health() { echo "$1 $AT \"GET ${4:-/} HTTP/1.1\" $2 $3 \"-\" \"curl/8.23.0\" \"$1\""; }
DONE='checkpoint complete: wrote 990001 buffers (0.1%); 0 WAL file(s) added, 0 removed, 0 recycled; write=1.000 s, sync=0.001 s, total=1.010 s; sync files=5, longest=0.001 s, average=0.001 s; distance=1 kB, estimate=1 kB; lsn=C/A2D47DD8, redo lsn=C/A18689D0'
HOUSE='housekeeper [deleted 990002 hist/trends, 0 events, 0 problems, 0 sessions, 0 alarms, 0 audit, 0 autoreg_host, 0 records, 0 sets, 0 expired device authentication records in 1.500000 sec, idle for 1 hour(s)]'
NOTIFY='POST /zabbix.php?action=notifications.get&output=ajax'
routine_as() {
    local name="$PFX-$1-routine${PROJECT:+-$PROJECT}" service="$1"
    shift
    SOURCES+=("$name")
    docker run -d --rm --name "$name" --label "com.docker.compose.project=$PFX-${PROJECT:-zabbix}" \
        --label "com.docker.compose.service=$service" "$BUSYBOX" \
        sh -c 'for l in "$@"; do echo "$l"; done; exec sleep 3600' sh "$@" >/dev/null
}
routine_as db \
    "$PG checkpoint starting: time" \
    "$PG $DONE" \
    "$PG checkpoint starting: wal KEEP-CKPT-WAL" \
    "$PG checkpoint starting: shutdown immediate" \
    "$PG checkpoint complete: wrote 880012 buffers (0.1%); ERROR: disk full; sync files=5, longest=0.001 s, average=0.001 s" \
    "2026-12-23 08:44:44.000 UTC [30] ERROR:  KEEP-DB-ERR at: LOG:  checkpoint starting: time"
routine_as server \
    "$ZBX executing housekeeper" \
    "$ZBX $HOUSE" \
    "$ZBX executing housekeeper KEEP-HK-TAIL" \
    "$ZBX housekeeper [deleted 880013 hist/trends, database error in 1.500000 sec, idle for 1 hour(s)]" \
    "$ZBX error reason for \"h:k\" changed: Cannot perform request: KEEP-FETCH" \
    "$ZBX item \"h:KEEP-SUPPORTED\" became supported" \
    "$ZBX item \"h:KEEP-UNSUPPORTED\" became not supported: x"
routine_as web \
    "$(access "$NOTIFY" 200 990003)" \
    "$(access 'POST /jsrpc.php?output=json-rpc' 200 990004)" \
    "$(access 'POST /zabbix.php?action=dashboard.config.hash' 200 990005)" \
    "$(access 'POST /zabbix.php?action=widget.problems.view' 200 990006)" \
    "$(access "$NOTIFY" 500 880001)" \
    "$(access 'POST /index.php' 200 880002)" \
    "$(access 'POST /api_jsonrpc.php' 200 880003)" \
    "$(access 'POST /zabbix.php?action=user.login' 200 880004)" \
    "$(access "$NOTIFY&x=1" 200 880005)" \
    "$(health 127.0.0.1 200 880006)" \
    "192.0.2.9 $AT \"POST /zabbix.php?action=widget.problems.view HTTP/1.1\" 200 880011 \"-\" \"curl/8.23.0\" \"-\""
routine_as frontend \
    "$(health 127.0.0.1 200 990007)" \
    "$(access "$NOTIFY" 200 990008) \"192.0.2.9\"" \
    "$(health 192.0.2.9 200 880007)" \
    "$(health 127.0.0.1 503 880008)" \
    "$(health 127.0.0.1 200 880009 /index.php)"
PROJECT=dns routine_as db "$PG checkpoint starting: time"
routine_as other \
    "$PG checkpoint starting: time" \
    "$(access "$NOTIFY" 200 880010)"
source_container long zabbix "MARK-LONG-LINE $LONG"

check "接收端沒開時來源容器照常啟動" "true true true true true" \
    "$(running "$PFX-dns") $(running "$PFX-db") $(running "$PFX-web") $(running "$PFX-server") $(running "$PFX-wifi")"
check "接收端沒開時轉送容器仍在執行" true "$(running "$PFX-forwarder")"
check "轉送容器不保留 capabilities" "[ALL]" "$(docker inspect -f '{{.HostConfig.CapDrop}}' "$PFX-forwarder")"
check "轉送容器禁止提權" yes "$(docker inspect -f '{{.HostConfig.SecurityOpt}}' "$PFX-forwarder" | grep -q 'no-new-privileges' && echo yes || echo no)"
check "轉送容器有記憶體上限" 134217728 "$(docker inspect -f '{{.HostConfig.Memory}}' "$PFX-forwarder")"
check "轉送容器有程序數上限" yes "$([ "$(docker inspect -f '{{.HostConfig.PidsLimit}}' "$PFX-forwarder")" -gt 0 ] 2>/dev/null && echo yes || echo no)"
sleep 8

dc up -d receiver >/dev/null 2>&1
ALL=(MARK-DNS-INFO MARK-DNS-QUERY MARK-DNS-ERR MARK-PG-LOG MARK-PG-ERR MARK-PG-FATAL MARK-PG-WARN
     MARK-NGX-ERR MARK-NGX-WARN MARK-NGX-NOTICE MARK-FPM-NOTICE MARK-STDERR-PLAIN
     MARK-ZBX-INFO MARK-ZBX-WORD MARK-KV-ERR MARK-JSON-ERR MARK-KV-WARN
     MARK-ANSI MARK-TZ-EAST MARK-TZ-WEST MARK-BRACKET MARK-SLASH
     MARK-SYS-PID MARK-SYS-APP MARK-SYS-MONTH MARK-SYS-MID
     MARK-PANIC MARK-FATAL MARK-PHP MARK-BARE
     MARK-KLOG-I MARK-KLOG-W MARK-KLOG-E MARK-KLOG-F
     MARK-JSON-INNER MARK-JSON-TEXT MARK-JSON-OUTER MARK-JSON-ONLY MARK-JSON-ARRAY MARK-JSON-CUT
     MARK-KV-TEXT MARK-KV-OUTER MARK-KV-ESC MARK-KV-CUT MARK-KV-LOOSE MARK-KV-TIME MARK-KV-QTIME MARK-KV-COMMA MARK-KV-MARKED MARK-KV-SYSLOG
     MARK-WARN MARK-CRIT MARK-KEEP-CRIT MARK-KEEP-GET MARK-KEEP-WARN
     MARK-ACCESS-KV MARK-ACCESS-ERR MARK-RETRY MARK-UPLOAD
     MARK-URL-EMERG MARK-URL-LEVEL MARK-UA-FATAL MARK-NGX-404 MARK-NGX-FORBIDDEN
     MARK-PY-ERR MARK-PY-FAILED MARK-PY-DIE "Traceback (most recent call last):" MARK-MID-ERR MARK-NO-ERROR)
check "接收端恢復後補送暫存的紀錄" yes "$(wait_for "${ALL[@]}" && echo yes || echo no)"
sleep 3

KEEPS=("KEEP-CKPT-WAL" "checkpoint starting: shutdown immediate" "KEEP-DB-ERR" "KEEP-HK-TAIL" "KEEP-FETCH" "KEEP-SUPPORTED" "KEEP-UNSUPPORTED" " 880001 " " 880002 " " 880003 " " 880004 " " 880005 " " 880006 " " 880007 " " 880008 " " 880009 " " 880010 " " 880011 " " 880012 " "deleted 880013 ")
check "非例行的 Zabbix 紀錄都有送到" yes "$(wait_for "${KEEPS[@]}" && echo yes || echo no)"
sleep 3
for m in "${KEEPS[@]}"; do
    check "保留 $m" 1 "$(count_of "$m")"
done
check "非 db 服務的 checkpoint 紀錄照送" 1 "$(line_of " $PFX-other-routine: " | grep -c 'checkpoint starting: time$' || true)"
check "非 Zabbix 專案的 db checkpoint 照送" 1 "$(line_of " $PFX-db-routine-dns: " | grep -c 'checkpoint starting: time$' || true)"
check "來源容器自己的紀錄保留" 1 "$(docker logs "$PFX-server-routine" 2>&1 | grep -c 'executing housekeeper$' || true)"
check "db 的例行 checkpoint 不送" 0 "$(line_of " $PFX-db-routine: " | grep -v KEEP-DB-ERR | grep -c 'LOG:  checkpoint starting: time$' || true)"
for n in 1 2 3 4 5 6 7 8; do
    check "不送例行紀錄 99000$n" 0 "$(count_of "99000$n")"
done
check "server 的 executing housekeeper 不送" 0 "$(line_of " $PFX-server-routine: " | grep -c 'executing housekeeper$' || true)"

declare -A WANT=(
    [MARK-DNS-INFO]=30 [MARK-DNS-QUERY]=28 [MARK-DNS-ERR]=28
    [MARK-PG-LOG]=30 [MARK-PG-ERR]=28 [MARK-PG-FATAL]=28 [MARK-PG-WARN]=28
    [MARK-NGX-ERR]=28 [MARK-NGX-WARN]=28 [MARK-NGX-NOTICE]=29 [MARK-FPM-NOTICE]=29 [MARK-STDERR-PLAIN]=30
    [MARK-ZBX-INFO]=30 [MARK-ZBX-WORD]=30 [MARK-KV-ERR]=28 [MARK-JSON-ERR]=28 [MARK-KV-WARN]=28
    [MARK-ANSI]=28 [MARK-TZ-EAST]=28 [MARK-TZ-WEST]=29 [MARK-BRACKET]=28 [MARK-SLASH]=31
    [MARK-SYS-PID]=28 [MARK-SYS-APP]=29 [MARK-SYS-MONTH]=30 [MARK-SYS-MID]=30
    [MARK-PANIC]=28 [MARK-FATAL]=28 [MARK-PHP]=28 [MARK-BARE]=28
    [MARK-KLOG-I]=30 [MARK-KLOG-W]=28 [MARK-KLOG-E]=28 [MARK-KLOG-F]=28
    [MARK-JSON-INNER]=30 [MARK-JSON-TEXT]=30 [MARK-JSON-OUTER]=28 [MARK-JSON-ONLY]=30 [MARK-JSON-ARRAY]=31 [MARK-JSON-CUT]=30
    [MARK-KV-TEXT]=30 [MARK-KV-OUTER]=28 [MARK-KV-ESC]=29 [MARK-KV-CUT]=30 [MARK-KV-LOOSE]=31 [MARK-KV-TIME]=28 [MARK-KV-QTIME]=28 [MARK-KV-COMMA]=28 [MARK-KV-MARKED]=28 [MARK-KV-SYSLOG]=28
    [MARK-WARN]=30 [MARK-CRIT]=30 [MARK-KEEP-CRIT]=30 [MARK-KEEP-GET]=30 [MARK-KEEP-WARN]=30
    [MARK-ACCESS-KV]=28 [MARK-ACCESS-ERR]=28 [MARK-RETRY]=30 [MARK-UPLOAD]=30
    [MARK-URL-EMERG]=30 [MARK-URL-LEVEL]=30 [MARK-UA-FATAL]=30 [MARK-NGX-404]=28 [MARK-NGX-FORBIDDEN]=28
    [MARK-PY-ERR]=28 [MARK-PY-FAILED]=28 [MARK-PY-DIE]=28 ["Traceback (most recent call last):"]=28 [MARK-MID-ERR]=30 [MARK-NO-ERROR]=30
)
for m in "${ALL[@]}"; do
    check "等級 $m" "${WANT[$m]}" "$(pri_of "$m")"
    check "只送一次 $m" 1 "$(count_of "$m")"
done
check "ANSI 顏色碼只把控制字元換成空白" yes "$(line_of MARK-ANSI | grep -qF ' [1;31mERROR: [0m MARK-ANSI' && echo yes || echo no)"
check "主機名稱是容器名稱" "$PFX-db" "$(host_of MARK-PG-ERR)"
check "程式名稱也是容器名稱" "$PFX-db" "$(app_of MARK-PG-ERR)"
check "主機名稱是容器名稱(DNS)" "$PFX-dns" "$(host_of MARK-DNS-INFO)"
check "時間是本機時間(和其他節點一樣),不是 UTC" yes "$(local_time_ok MARK-PG-ERR)"
check "時間是本機時間(DNS)" yes "$(local_time_ok MARK-DNS-INFO)"
check "訊息沒有 UTF-8 BOM" 0 "$(received | grep -ac $'\xef\xbb\xbf' || true)"
check "訊息直接接在「容器名稱: 」之後" yes "$(line_of MARK-DNS-INFO | grep -q " $PFX-dns $PFX-dns: \\[INFO\\] plugin/reload" && echo yes || echo no)"
check "訊息不帶結尾換行或 JSON" yes "$(line_of MARK-DNS-INFO | grep -q 'SHA512 = MARK-DNS-INFO$' && echo yes || echo no)"
check "不在名單的專案不轉送" 0 "$(count_of MARK-EXCLUDED)"
check "不轉送自己的紀錄" 0 "$(received | grep -acF " $PFX-forwarder " || true)"

router_send() {
    local ip="$1"
    shift
    docker run --rm --network "$PFX-lab" --ip "$ip" -e FORWARDER_IP "$BUSYBOX" \
        sh -c 'for l in "$@"; do printf "%s" "$l" | nc -u -w1 "$FORWARDER_IP" 5514; done' sh "$@" >/dev/null 2>&1
}
router_send "$ROUTER_IP" \
    "<8>Dec 29 11:44:19 GT-TEST httpd: MARK-RTR-EMERG" \
    "<11>Dec 29 11:44:19 GT-TEST rc_service: MARK-RTR-ERR" \
    "<10>Dec 29 11:44:19 GT-TEST rc_service: MARK-RTR-CRIT" \
    "<13>Dec 29 11:44:19 GT-TEST kernel: MARK-RTR-KERN" \
    "<8>Dec 29 11:44:19 GT-TEST dnsmasq[123]: MARK-RTR-PID" \
    "<8>Dec 29 11:44:19 GT-TEST httpd: MARK-RTR-CTRL"$'\x1b'"[0m tail" \
    "<8>Dec 29 11:44:19 GT-TEST ubinfo: MARK-RTR-NL first"$'\n'"second line"
router_send "$SIM_IP" \
    "Dec 31 20:53:39 user.info zHttpd: Account: User 'x' : logout" \
    "Dec 31 09:42:10 kern.notice ZTR69: Attached to schema shared memory" \
    "Dec 31 09:42:10 user.debug CM: libtrm_init." \
    "Dec 31 09:42:10 local7.warn CM: MARK-SIM-WARN" \
    "Dec 31 09:42:10 daemon.err CM: MARK-SIM-ERR" \
    "Dec 31 09:42:10 user.emerg CM: MARK-SIM-EMERG" \
    "Dec 31 09:42:10 kern.unknown CM: MARK-SIM-UNKNOWN" \
    "<13>Dec 31 09:42:10 original CM[42]: MARK-SIM-NAME"
router_send "$ROUTER_IP" \
    "Dec 31 09:42:10 user.info CM: MARK-SIM-DEFAULT" \
    "<13>Dec 31 09:42:10 kern.debug CM: MARK-SIM-PRI" \
    "<13>Dec 31 09:42:10 gateway.lan CM: MARK-RTR-DOTTED"
router_send "$SPOOF_IP" "<11>Dec 29 11:44:19 GT-TEST httpd: MARK-RTR-SPOOF"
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
router_send "$ROUTER_IP" "<13>Dec 29 11:44:19 GT-TEST kernel: MARK-RTR-LONG ${LONG:0:4000}"
check "超過 2 KB 的紀錄有送到" yes "$(wait_for MARK-LONG-LINE MARK-RTR-LONG && echo yes || echo no)"
check "容器的長紀錄截到剛好 2048 bytes(含換行)" 2048 "$(line_of MARK-LONG-LINE | wc -c)"
check "路由器的長紀錄截到剛好 2048 bytes(含換行)" 2048 "$(line_of MARK-RTR-LONG | wc -c)"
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
