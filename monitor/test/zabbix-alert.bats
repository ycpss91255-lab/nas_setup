#!/usr/bin/env bats

setup() {
    export ZABBIX_SYSLOG_STATE="$BATS_TEST_TMPDIR/state"
    script="$BATS_TEST_DIRNAME/../zabbix/alertscripts/zabbix-syslog.sh"
    trigger="Host down: no response for 3 checks"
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

@test "Host down: PROBLEM 用 since 顯示下線時間和檢查頻率" {
    send_event PROBLEM 1704067200 1704067380
    check_line "主機下線:$node,08:00 起連續 3 次檢查(每 30 分鐘一次)都沒有回應"
}

@test "Host down: RECOVERY 用 recovered 顯示恢復時間並依指定時區跨日" {
    send_event PROBLEM 1704067200 0 -03:30
    send_event RECOVERY 1704067200 1704067380 -03:30
    check_line "主機恢復:$node,20:33 恢復回應"
}

check_now() {
    local before after stamp
    before="$(TZ=UTC-8 date +%H:%M)"
    send_event "$1" "$3" "$4"
    after="$(TZ=UTC-8 date +%H:%M)"
    stamp="$(awk '{print substr($3,1,5)}' <<< "$output")"
    [[ "$stamp" == "$before" || "$stamp" == "$after" ]]
    check_line "${2/HH:MM/$stamp}"
}

@test "Host down: since 非數字時用現在時間" {
    check_now PROBLEM "主機下線:$node,HH:MM 起連續 3 次檢查(每 30 分鐘一次)都沒有回應" unknown 1704067380
}

@test "Host down: recovered 非數字時用現在時間" {
    send_event PROBLEM 1704067200 0
    check_now RECOVERY "主機恢復:$node,HH:MM 恢復回應" 1704067200 unknown
}

@test "非主機下線事件的 since 或 recovered 非數字時也用現在時間" {
    trigger="NAS: no ICMP reply"
    check_now PROBLEM "NAS 沒有回應 ping,HH:MM 起" unknown 1704067380
    check_now RECOVERY "NAS 恢復回應 ping,HH:MM" 1704067200 unknown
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

check_messages() {
    trigger="$1"
    send_event PROBLEM 1704067200 1704067380
    check_line "$2"
    send_event RECOVERY 1704067200 1704067380
    check_line "$3"
}

@test "實驗室對外線路中斷與恢復" {
    check_messages "Lab uplink down" "實驗室對外線路中斷:$node,08:00 起連不到外網" "實驗室對外線路恢復:$node,08:03 恢復"
}

@test "DNS UDP 沒有回應與恢復" {
    check_messages "Lab DNS: no answer over UDP" "實驗室 DNS 沒有回應(UDP),08:00 起" "實驗室 DNS 恢復回應(UDP),08:03"
}

@test "DNS TCP 沒有回應與恢復" {
    check_messages "Lab DNS: no answer over TCP" "實驗室 DNS 沒有回應(TCP),08:00 起" "實驗室 DNS 恢復回應(TCP),08:03"
}

@test "DNS 回答錯誤與恢復" {
    check_messages "Lab DNS: wrong answer" "實驗室 DNS 回答錯誤,08:00 起" "實驗室 DNS 回答恢復正常,08:03"
}

@test "DNS 檢查程式離線與恢復" {
    check_messages "Lab DNS: checker agent unavailable" "DNS 檢查程式離線,08:00 起無法檢查 DNS" "DNS 檢查程式恢復,08:03"
}

@test "NAS ping 沒有回應與恢復" {
    check_messages "NAS: no ICMP reply" "NAS 沒有回應 ping,08:00 起" "NAS 恢復回應 ping,08:03"
}

@test "NAS TCP 沒有回應與恢復都顯示埠號" {
    check_messages "NAS: TCP 8443 not answering" "NAS 的 8443 埠沒有回應,08:00 起" "NAS 的 8443 埠恢復回應,08:03"
}

@test "Host down: 出現在中間時使用未知事件的告警與恢復訊息" {
    trigger="Other Host down: check"
    check_messages "$trigger" "監控告警:$node 發生「$trigger」,08:00 起" "監控恢復:$node 的「$trigger」已恢復,08:03"
}
