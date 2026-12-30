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
    scope = [("3", "2", "Lab uplink down"), ("3", "0", "Host down: no response for 3 checks")]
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
    if sys.argv[2] == "unrelated":
        ops = {"0": lambda n, v: n == v, "2": lambda n, v: v in n}
        for name in ("Other Host down: check", "Host down: something else"):
            hit = [c for c in f["conditions"] if c["conditiontype"] == "3" and ops[c["operator"]](name, c["value"])]
            assert not hit, (name, hit)
PY
}

@test "syslog action 有無 DNS 都以 OR 加入 contains Host down: 且不加入 host group" {
    check_syslog action
}

@test "名稱含 Host down: 的其他 trigger 不寄信" {
    check_syslog unrelated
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

@test "Host down: PROBLEM 顯示第一次失敗時間(觸發時間往前兩次檢查)" {
    send_event PROBLEM 1704070800 1704070980
    check_line "Host down: $node has not responded since 08:00 (3 checks, 90 min)."
}

@test "Host down: RECOVERY 用 recovered 顯示恢復時間並依指定時區跨日" {
    send_event PROBLEM 1704067200 0 -03:30
    send_event RECOVERY 1704067200 1704067380 -03:30
    check_line "Host up: $node responding again since 20:33."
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
    check_now PROBLEM "Host down: $node has not responded since HH:MM (3 checks, 90 min)." unknown 1704067380
}

@test "Host down: recovered 非數字時用現在時間" {
    send_event PROBLEM 1704067200 0
    check_now RECOVERY "Host up: $node responding again since HH:MM." 1704067200 unknown
}

@test "非主機下線事件的 since 或 recovered 非數字時也用現在時間" {
    trigger="Lab DNS: wrong answer"
    check_now PROBLEM "Lab DNS wrong answer: incorrect records since HH:MM." unknown 1704067380
    check_now RECOVERY "Lab DNS fixed: correct answers again since HH:MM." 1704067200 unknown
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
    check_messages "Lab uplink down" "Lab uplink down: $node cannot reach the internet since 08:00." "Lab uplink up: $node reaching the internet again since 08:03."
}

@test "DNS UDP 沒有回應與恢復" {
    check_messages "Lab DNS: no answer over UDP" "Lab DNS down: no answer over UDP since 08:00." "Lab DNS up: answering over UDP again since 08:03."
}

@test "DNS TCP 沒有回應與恢復" {
    check_messages "Lab DNS: no answer over TCP" "Lab DNS down: no answer over TCP since 08:00." "Lab DNS up: answering over TCP again since 08:03."
}

@test "DNS 回答錯誤與恢復" {
    check_messages "Lab DNS: wrong answer" "Lab DNS wrong answer: incorrect records since 08:00." "Lab DNS fixed: correct answers again since 08:03."
}

@test "DNS 檢查程式離線與恢復" {
    check_messages "Lab DNS: checker agent unavailable" "DNS checker offline: cannot check Lab DNS since 08:00." "DNS checker online: checking Lab DNS again since 08:03."
}

@test "Host down: 出現在中間時使用未知事件的告警與恢復訊息" {
    trigger="Other Host down: check"
    check_messages "$trigger" "Monitoring alert: $node has an unclassified problem (event 101), see the monitoring web page." "Monitoring recovered: $node problem (event 101) resolved at 08:03."
}

@test "對外線路中斷名稱帶後綴也能辨識" {
    check_messages "Lab uplink down: no route" "Lab uplink down: $node cannot reach the internet since 08:00." "Lab uplink up: $node reaching the internet again since 08:03."
}

@test "憑證檢查沒有資料與恢復" {
    check_messages "Lab certificates: node-01:443 has no data" "Certificate check failed: no data for node-01:443 since 08:00." "Certificate check recovered: data for node-01:443 again since 08:03."
}

@test "憑證快到期與更新" {
    check_messages "Lab certificates: node-01:443 expires in less than 30 days" "Certificate expiring: node-01:443 expires in less than 30 days (seen 08:00)." "Certificate renewed: node-01:443 no longer expiring soon (08:03)."
}

@test "憑證無效與恢復有效" {
    check_messages "Lab certificates: node-01:443 not valid for the lab CA" "Certificate invalid: node-01:443 is not signed by the lab CA or has expired since 08:00." "Certificate valid: node-01:443 is valid again since 08:03."
}

@test "實驗室憑證簽發中心快到期與提醒解除" {
    check_messages "Lab certificates: CA expires in less than 90 days" "Lab CA expiring: expires in less than 90 days (seen 08:00)." "Lab CA renewed: no longer expiring soon (08:03)."
}

@test "所有已知告警與恢復都不使用未分類訊息或夾帶原始欄位" {
    local forbidden='Monitoring alert:|Monitoring recovered:|trigger=|PROBLEM|RECOVERY|host=|severity=|event='
    for trigger in \
        "Host down: no response for 3 checks" \
        "Lab uplink down" "Lab uplink down: no route" \
        "Lab DNS: no answer over UDP" "Lab DNS: no answer over TCP" \
        "Lab DNS: wrong answer" "Lab DNS: checker agent unavailable" \
        "Lab certificates: node-01:443 has no data" \
        "Lab certificates: node-01:443 expires in less than 30 days" \
        "Lab certificates: node-01:443 not valid for the lab CA" \
        "Lab certificates: CA expires in less than 90 days"; do
        rm -f "$ZABBIX_SYSLOG_STATE/trigger-12"
        for state in PROBLEM RECOVERY; do
            send_event "$state" 1704067200 1704067380
            [[ "$output" == *"zabbix-alert: "* && ! "$output" =~ $forbidden ]]
        done
    done
}
