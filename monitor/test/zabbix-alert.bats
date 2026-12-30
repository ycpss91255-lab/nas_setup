#!/usr/bin/env bats

setup() {
    export ZABBIX_SYSLOG_STATE="$BATS_TEST_TMPDIR/state"
    script="$BATS_TEST_DIRNAME/../zabbix/alertscripts/zabbix-syslog.sh"
    trigger="Host down: no response for 3m"
    node="test-$$"
}

check_syslog() {
    python3 - "$BATS_TEST_DIRNAME/../zabbix/zabbix-alert.py" "$1" <<'PY'
import importlib.util
import itertools
import re
import sys
from unittest.mock import Mock

spec = importlib.util.spec_from_file_location("alert", sys.argv[1])
alert = importlib.util.module_from_spec(spec)
spec.loader.exec_module(alert)
for dns in (True, False):
    results = {
        "user.get": [{"userid": "1", "medias": []}],
        "host.get": [{"hostid": "42"}] if dns else [],
        "mediatype.create": {"mediatypeids": ["7"]},
    }
    alert.call = Mock(side_effect=lambda method, params, auth: results.get(method, []))
    alert.section_syslog(None, {"SYSLOG_HOST": "test"})
    calls = alert.call.call_args_list
    media, = [args[1] for args, kw in calls if args[0] == "mediatype.create"]
    assert media["name"] == "Lab syslog" and media["exec_path"] == "zabbix-syslog.sh", media
    if sys.argv[2] == "message":
        templates = media["message_templates"]
        assert {t["subject"] for t in templates} == {"PROBLEM", "RECOVERY"}
        for t in templates:
            lines = t["message"].splitlines()
            assert "since={EVENT.TIMESTAMP}" in lines and "recovered={EVENT.RECOVERY.TIMESTAMP}" in lines, lines
        continue
    action, = [args[1] for args, kw in calls if args[0] == "action.create"]
    f = action["filter"]
    assert f["evaltype"] == "3" and all(c["conditiontype"] != "0" for c in f["conditions"]), f
    scope = [("3", "2", "Lab uplink down"), ("3", "2", "Host down:")]
    if dns:
        scope.append(("1", "0", "42"))
    keys = scope + [("4", "5", "3"), ("16", "11", "")]
    ids = {(c["conditiontype"], c["operator"], c.get("value", "")): c["formulaid"] for c in f["conditions"]}
    assert set(ids) == set(keys), ids
    for values in itertools.product((False, True), repeat=len(keys)):
        flags = dict(zip((ids[k] for k in keys), values))
        expr = re.sub(r"[A-Z]+", lambda m: str(flags[m[0]]), f["formula"])
        assert re.fullmatch(r"(True|False|and|or|[ ()])+", expr), expr
        assert eval(expr, {"__builtins__": {}}) == (any(values[:-2]) and all(values[-2:])), (f, flags)
PY
}

@test "syslog action 有無 DNS 都以 OR 加入 contains Host down: 且不加入 host group" {
    check_syslog action
}

@test "Lab syslog 的 PROBLEM 與 RECOVERY 都傳送 since 和 recovered" {
    check_syslog message
}

send_event() {
    local body="host=$node
trigger=$trigger
severity=High
event=${5:-101}
trigger_id=12
since=$2
recovered=$3"
    timeout() {
        [[ "$4" == *'/dev/tcp/'* ]] || return 1
        printf '%s\n' "$6"
    }
    export -f timeout
    run bash "$script" "$node" 514 600 "${4:-+08:00}" "$1" "$body"
    [ "$status" -eq 0 ]
}

check_line() {
    local header='^<27>[A-Za-z]{3} [ 0-3][0-9] [0-9]{2}:[0-9]{2}:[0-9]{2} zabbix zabbix-alert: '
    [[ "$output" =~ $header ]]
    [ "${output#*zabbix-alert: }" = "$1" ]
}

@test "Host down: PROBLEM 用 since 送 host-down" {
    send_event PROBLEM 1704067200 1704067380
    check_line "host-down host=$node since=2024-01-01T08:00:00+08:00"
}

@test "Host down: RECOVERY 用 recovered 送 host-up 並依指定時區跨日" {
    send_event PROBLEM 1704067200 0 -03:30
    send_event RECOVERY 1704067200 1704067380 -03:30
    check_line "host-up host=$node since=2023-12-31T20:33:00-03:30"
}

check_now() {
    local before after stamp epoch
    before="$(date +%s)"
    send_event "$1" "$3" "$4"
    after="$(date +%s)"
    stamp="${output##*since=}"
    check_line "$2 host=$node since=$stamp"
    [[ "$stamp" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\+08:00$ ]]
    epoch="$(date -d "$stamp" +%s)"
    (( before <= epoch && epoch <= after ))
}

@test "Host down: since 非數字時用現在時間" {
    check_now PROBLEM host-down unknown 1704067380
}

@test "Host down: recovered 非數字時用現在時間" {
    send_event PROBLEM 1704067200 0
    check_now RECOVERY host-up 1704067200 unknown
}

@test "Host down: rate limit 內重複事件與對應恢復都不送" {
    send_event PROBLEM 1704067200 0
    [ -f "$ZABBIX_SYSLOG_STATE/event-101" ]
    send_event RECOVERY 1704067200 1704067380
    [ ! -e "$ZABBIX_SYSLOG_STATE/event-101" ]
    send_event PROBLEM 1704067400 0 +08:00 102
    [[ "$output" == "suppressed event 102:"* ]]
    send_event RECOVERY 1704067400 1704067500 +08:00 102
    [[ "$output" == "suppressed recovery of event 102:"* ]]
}

@test "Host down: 出現在中間時 PROBLEM 和 RECOVERY 維持原格式" {
    trigger="Other Host down: check"
    for state in PROBLEM RECOVERY; do
        send_event "$state" 1704067200 1704067380
        check_line "$state host=\"$node\" trigger=\"$trigger\" severity=High event=101"
    done
}
