#!/usr/bin/env bats

setup() {
    T="$(mktemp -d)"
    export ZABBIX_SYSLOG_STATE="$T/state"
    script="$BATS_TEST_DIRNAME/../zabbix/alertscripts/zabbix-syslog.sh"
    trigger="Host down: no response for 3 checks"
    node="test-$$"
}

teardown() {
    rm -rf "$T"
}

check_syslog() {
    python3 - "$BATS_TEST_DIRNAME/../zabbix/zabbix-alert.py" "$1" <<'PY'
import importlib.util
import itertools
import re
import sys
from pathlib import Path
from unittest.mock import Mock

spec = importlib.util.spec_from_file_location("alert", sys.argv[1])
alert = importlib.util.module_from_spec(spec)
spec.loader.exec_module(alert)
if sys.argv[2] == "tag":
    spec = importlib.util.spec_from_file_location("setup", Path(sys.argv[1]).with_name("zabbix-setup.py"))
    setup = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(setup)
    assert alert.HOST_DOWN_TAG == setup.HOST_DOWN_TAG == {"tag": "lab-mail", "value": "host-down"}
    assert alert.DISK_FULL_TAG == setup.DISK_FULL_TAG == {"tag": "lab-mail", "value": "disk-full"}
    sys.exit()

legal_ops = {
    "0": {"0", "1"}, "1": {"0", "1"}, "2": {"0", "1"}, "3": {"2", "3"},
    "4": {"0", "1", "5", "6"}, "6": {"4", "7"}, "13": {"0", "1"}, "16": {"10", "11"},
    "25": {"0", "1", "2", "3"}, "26": {"0", "1", "2", "3"},
}
managed = [{"tag": "managed-by", "value": "zabbix-alert"}]
for dns in (True, False):
    results = {
        "user.get": [{"userid": "1", "medias": []}],
        "mediatype.create": {"mediatypeids": ["7"]},
    }

    def fake(method, params, auth):
        if method == "host.get":
            name = params["filter"]["host"]
            if name == "Lab DNS" and dns:
                return [{"hostid": "42", "tags": managed}]
            if name == "Lab certificates":
                return [{"hostid": "43", "tags": managed}]
            return []
        return results.get(method, [])

    alert.call = Mock(side_effect=fake)
    alert.state = Mock(write=alert.call)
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
        params = [p["value"] for p in sorted(media["parameters"], key=lambda p: int(p["sortorder"]))]
        assert params == ["test", "514", "+00:00", "{ALERT.SUBJECT}", "{ALERT.MESSAGE}"], params
        continue
    action, = [args[1] for args, kw in calls if args[0] == "action.create"]
    f = action["filter"]
    assert f["evaltype"] == "3" and all(c["conditiontype"] != "0" for c in f["conditions"]), f
    host_down = ("26", "0", "host-down", "lab-mail")
    disk_full = ("26", "0", "disk-full", "lab-mail")
    scope = [host_down, disk_full, ("1", "0", "43", "")]
    if dns:
        scope.append(("1", "0", "42", ""))
    keys = scope + [("4", "5", "3", ""), ("16", "11", "", "")]
    ids = {}
    for c in f["conditions"]:
        kind, op = c["conditiontype"], c["operator"]
        assert op in legal_ops[kind], c
        if kind == "26":
            assert c.get("value2"), c
        ids[kind, op, c.get("value", ""), c.get("value2", "")] = c["formulaid"]
    assert set(ids) == set(keys), ids
    assert ids[host_down] == "F", ids
    for values in itertools.product((False, True), repeat=len(keys)):
        flags = dict(zip((ids[k] for k in keys), values))
        expr = re.sub(r"[A-Z]+", lambda m: str(flags[m[0]]), f["formula"])
        assert re.fullmatch(r"(True|False|and|or|[ ()])+", expr), expr
        assert eval(expr, {"__builtins__": {}}) == (any(values[:-2]) and all(values[-2:])), (f, flags)
    if sys.argv[2] == "unrelated":
        def hits(name, tags):
            hit = set()
            for key, formulaid in ids.items():
                kind, op, value, value2 = key
                if kind == "3" and ((op == "2" and value in name) or (op == "3" and value not in name)):
                    hit.add(formulaid)
                if kind == "26" and op == "0" and any(t["tag"] == value2 and t["value"] == value for t in tags):
                    hit.add(formulaid)
            return hit

        assert not hits("Host down: something else", [])
        assert not hits("Other Host down: check", [])
        assert hits("Host down: no response for 3 checks", [{"tag": "lab-mail", "value": "host-down"}]) == {"F"}
        assert not hits("Linux: FS [/]: Space is critically low", [{"tag": "scope", "value": "capacity"}])
        assert hits("Linux: FS [/]: Space is critically low", [{"tag": "lab-mail", "value": "disk-full"}]) == {ids[disk_full]}
PY
}

@test "syslog action 有無 DNS 都以 OR 加入 Host down 事件標籤、不加入 host group 也不比對 uplink 名稱" {
    check_syslog action
}

@test "沒有 Host down 事件標籤的 trigger 不寄信" {
    check_syslog unrelated
}

@test "syslog action 與 Host down trigger 使用相同的事件標籤" {
    check_syslog tag
}

@test "Lab syslog 的 PROBLEM 與 RECOVERY 都傳送 since 和 recovered,參數沒有 rate limit" {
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
    run bash "$script" "$node" 514 "${4:-+08:00}" "$1" "$body"
    [ "$status" -eq 0 ]
}

check_line() {
    local header='^<27>[A-Za-z]{3} [ 0-3][0-9] [0-9]{2}:[0-9]{2}:[0-9]{2} zabbix zabbix-alert: '
    [[ "$output" =~ $header ]]
    [ "${output#*zabbix-alert: }" = "$1" ]
}

@test "Host down: PROBLEM 顯示估算的第一次失敗時間(觸發時間往前兩次檢查)" {
    send_event PROBLEM 1704067320 1704067500
    check_line "Host down: $node has not responded since about 08:00 (3 checks, 3 min)."
}

@test "Host down: RECOVERY 用 recovered 顯示恢復時間並依指定時區跨日" {
    send_event PROBLEM 1704067200 0 -03:30
    send_event RECOVERY 1704067200 1704067380 -03:30
    check_line "Host up: $node responding again since 20:33 (problem since 2023-12-31 20:28)."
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
    check_now PROBLEM "Host down: $node has not responded since about HH:MM (3 checks, 3 min)." unknown 1704067380
}

@test "Host down: recovered 非數字時用現在時間" {
    send_event PROBLEM 1704067200 0
    check_now RECOVERY "Host up: $node responding again since HH:MM (problem since 2024-01-01 07:58)." 1704067200 unknown
}

@test "非主機下線事件的 since 或 recovered 非數字時也用現在時間" {
    trigger="Lab DNS: wrong answer"
    check_now PROBLEM "Lab DNS wrong answer: incorrect records since HH:MM." unknown 1704067380
    check_now RECOVERY "Lab DNS fixed: correct answers again since HH:MM (problem since 2024-01-01 08:00)." 1704067200 unknown
}

@test "RECOVERY 的 since 非數字時不寫發生時間" {
    trigger="Lab DNS: wrong answer"
    send_event PROBLEM unknown 0
    send_event RECOVERY unknown 1704067380
    check_line "Lab DNS fixed: correct answers again since 08:03."
}

@test "同一個 event 未恢復前不重送 PROBLEM,超過七天也不重送，恢復只送一次" {
    send_event PROBLEM 1704067200 0
    [ -f "$ZABBIX_SYSLOG_STATE/event-101" ]
    send_event PROBLEM 1704067200 0
    [[ "$output" == "suppressed event 101:"* ]]
    touch -d '8 days ago' "$ZABBIX_SYSLOG_STATE/event-101"
    send_event PROBLEM 1704067200 0
    [[ "$output" == "suppressed event 101:"* ]]
    send_event RECOVERY 1704067200 1704067380
    [[ "$output" == *"zabbix-alert: Host up: "* ]]
    [ ! -e "$ZABBIX_SYSLOG_STATE/event-101" ]
    send_event RECOVERY 1704067200 1704067380
    [[ "$output" == "suppressed recovery of event 101:"* ]]
}

@test "同一個 trigger 恢復後馬上再發生是新 event,照送 PROBLEM 與 RECOVERY" {
    send_event PROBLEM 1704067200 0
    send_event RECOVERY 1704067200 1704067380
    send_event PROBLEM 1704067400 0 +08:00 102
    [[ "$output" == *"zabbix-alert: Host down: "* ]]
    send_event RECOVERY 1704067400 1704067500 +08:00 102
    [[ "$output" == *"zabbix-alert: Host up: "* ]]
}

@test "沒送出 PROBLEM 的 event 也不送 RECOVERY" {
    send_event RECOVERY 1704067200 1704067380 +08:00 103
    [[ "$output" == "suppressed recovery of event 103:"* ]]
}

@test "舊版六個參數(含 rate limit)仍送出 PROBLEM 與 RECOVERY" {
    timeout() {
        [[ "$4" == *'/dev/tcp/'* ]] || return 1
        printf '%s\n' "$6"
    }
    export -f timeout
    run bash "$script" "$node" 514 600 +08:00 PROBLEM $'host=h\ntrigger=Lab DNS: wrong answer\nevent=104\ntrigger_id=12\nsince=1704067200'
    [ "$status" -eq 0 ]
    check_line "Lab DNS wrong answer: incorrect records since 08:00."
    run bash "$script" "$node" 514 600 +08:00 RECOVERY $'host=h\ntrigger=Lab DNS: wrong answer\nevent=104\ntrigger_id=12\nsince=1704067200\nrecovered=1704067380'
    [ "$status" -eq 0 ]
    check_line "Lab DNS fixed: correct answers again since 08:03 (problem since 2024-01-01 08:00)."
}

check_messages() {
    trigger="$1"
    send_event PROBLEM 1704067200 1704067380
    check_line "$2"
    send_event RECOVERY 1704067200 1704067380
    check_line "$3"
}

@test "實驗室對外線路中斷與恢復" {
    check_messages "Lab uplink down" "Lab uplink down: $node cannot reach the internet since 08:00." "Lab uplink up: $node reaching the internet again since 08:03 (problem since 2024-01-01 08:00)."
}

@test "DNS 沒有回應與恢復(UDP、TCP 合併成一個 trigger)" {
    check_messages "Lab DNS: no answer" "Lab DNS down: no answer since 08:00." "Lab DNS up: answering again since 08:03 (problem since 2024-01-01 08:00)."
}

@test "DNS 回答錯誤與恢復" {
    check_messages "Lab DNS: wrong answer" "Lab DNS wrong answer: incorrect records since 08:00." "Lab DNS fixed: correct answers again since 08:03 (problem since 2024-01-01 08:00)."
}

@test "DNS 檢查程式離線與恢復" {
    check_messages "Lab DNS: checker agent unavailable" "DNS checker offline: cannot check Lab DNS since 08:00." "DNS checker online: checking Lab DNS again since 08:03 (problem since 2024-01-01 08:00)."
}

@test "Host down: 出現在中間時使用未知事件的告警與恢復訊息" {
    trigger="Other Host down: check"
    check_messages "$trigger" "Monitoring alert: $node has an unclassified problem (event 101), see the monitoring web page." "Monitoring recovered: $node problem (event 101) resolved at 08:03 (problem since 2024-01-01 08:00)."
}

@test "對外線路中斷名稱帶後綴也能辨識" {
    check_messages "Lab uplink down: no route" "Lab uplink down: $node cannot reach the internet since 08:00." "Lab uplink up: $node reaching the internet again since 08:03 (problem since 2024-01-01 08:00)."
}

@test "對外線路中斷名稱帶前綴也能辨識" {
    check_messages "WAN: Lab uplink down" "Lab uplink down: $node cannot reach the internet since 08:00." "Lab uplink up: $node reaching the internet again since 08:03 (problem since 2024-01-01 08:00)."
}

@test "憑證檢查沒有資料與恢復" {
    check_messages "Lab certificates: node-01:443 has no data" "Certificate check failed: no data for node-01:443 since 08:00." "Certificate check recovered: data for node-01:443 again since 08:03 (problem since 2024-01-01 08:00)."
}

@test "憑證快到期與更新" {
    check_messages "Lab certificates: node-01:443 expires in less than 30 days" "Certificate expiring: node-01:443 expires in less than 30 days (seen 08:00)." "Certificate renewed: node-01:443 no longer expiring soon (08:03) (problem since 2024-01-01 08:00)."
}

@test "憑證無效與恢復有效" {
    check_messages "Lab certificates: node-01:443 not valid for the lab CA" "Certificate invalid: node-01:443 is not signed by the lab CA or has expired since 08:00." "Certificate valid: node-01:443 is valid again since 08:03 (problem since 2024-01-01 08:00)."
}

@test "實驗室憑證簽發中心快到期與提醒解除" {
    check_messages "Lab certificates: CA expires in less than 90 days" "Lab CA expiring: expires in less than 90 days (seen 08:00)." "Lab CA renewed: no longer expiring soon (08:03) (problem since 2024-01-01 08:00)."
}

@test "所有已知告警與恢復都不使用未分類訊息或夾帶原始欄位" {
    local forbidden='Monitoring alert:|Monitoring recovered:|trigger=|PROBLEM|RECOVERY|host=|severity=|event='
    for trigger in \
        "Host down: no response for 3 checks" \
        "Lab uplink down" "Lab uplink down: no route" \
        "Lab DNS: no answer" \
        "Lab DNS: wrong answer" "Lab DNS: checker agent unavailable" \
        "Lab certificates: node-01:443 has no data" \
        "Lab certificates: node-01:443 expires in less than 30 days" \
        "Lab certificates: node-01:443 not valid for the lab CA" \
        "Lab certificates: CA expires in less than 90 days"; do
        for state in PROBLEM RECOVERY; do
            send_event "$state" 1704067200 1704067380
            [[ "$output" == *"zabbix-alert: "* ]]
            [[ ! "$output" =~ $forbidden ]]
        done
    done
}

replace_action() {
    python3 - "$BATS_TEST_DIRNAME/../zabbix/zabbix-alert.py" "$1" <<'PY'
import importlib.util
import sys
from unittest.mock import Mock

spec = importlib.util.spec_from_file_location("alert", sys.argv[1])
alert = importlib.util.module_from_spec(spec)
spec.loader.exec_module(alert)
assert alert.ACTION_NAME == "Lab syslog: DNS, agent, uplink, certificates"
existing = {alert.LEGACY_ACTION_NAME: "11"}
if sys.argv[2] == "both":
    existing[alert.ACTION_NAME] = "12"
results = {"user.get": [{"userid": "1", "medias": []}], "mediatype.create": {"mediatypeids": ["7"]}}


def fake(method, params, auth):
    if method == "action.get":
        name = params["filter"]["name"]
        return [{"actionid": existing[name]}] if name in existing else []
    return results.get(method, [])


alert.call = Mock(side_effect=fake)
alert.state = Mock(write=alert.call)
alert.section_syslog(None, {"SYSLOG_HOST": "test"})
calls = [(args[0], args[1]) for args, kw in alert.call.call_args_list if args[0].startswith("action.")
         and args[0] != "action.get"]
assert not [c for c in calls if c[0] == "action.create"], calls
updates = [p for m, p in calls if m == "action.update"]
deletes = [p for m, p in calls if m == "action.delete"]
assert len(updates) == 1 and updates[0]["name"] == alert.ACTION_NAME, updates
if sys.argv[2] == "both":
    assert updates[0]["actionid"] == "12" and deletes == [["11"]], calls
else:
    assert updates[0]["actionid"] == "11" and not deletes, calls
PY
}

@test "syslog:只有舊名稱 action 時改名沿用，不另建第二個" {
    replace_action legacy
}

@test "syslog:新舊名稱 action 並存時要求移除舊的，只更新新名稱" {
    replace_action both
}

@test "zabbix-alert 建立的憑證 trigger 名稱都對應到英文文案" {
    names="$(python3 - "$BATS_TEST_DIRNAME/../zabbix/zabbix-alert.py" <<'PY'
import importlib.util
import sys
from unittest.mock import Mock

spec = importlib.util.spec_from_file_location("alert", sys.argv[1])
alert = importlib.util.module_from_spec(spec)
spec.loader.exec_module(alert)
got = []
alert.ca_expiry = Mock(return_value=2000000000)
alert.ensure_host = Mock(return_value="1")
alert.ensure_agent_interface = Mock(return_value="2")
alert.sync_checks = Mock(side_effect=lambda auth, hostid, items, triggers: got.extend(triggers))
alert.set_dependencies = Mock()
alert.log = Mock()
alert.section_cert(None, {"CERT_HOST": "nas.example.test", "CERT_PORTS": "636"})
macros = {"{$CERT_WARN_DAYS}": "60", "{$CERT_CRIT_DAYS}": "14", "{$CA_WARN_DAYS}": "180"}
for t in got:
    name = t["description"]
    for k, v in macros.items():
        name = name.replace(k, v)
    print(name)
PY
)"
    [ "$(wc -l <<<"$names")" -eq 5 ]
    local n=0
    while IFS= read -r trigger; do
        n=$((n + 1))
        for state in PROBLEM RECOVERY; do
            send_event "$state" 1704067200 1704067380 +08:00 "$n"
            [[ "$output" =~ zabbix-alert:\ (Certificate|Lab\ CA)\  ]]
            [[ ! "$output" =~ Monitoring|trigger=|host= ]]
        done
    done <<<"$names"
}

@test "磁碟快滿時寄英文一句話，含主機、掛載點、門檻與時間" {
    node=node-01
    trigger='Linux: FS [/home]: Space is critically low (used > 90%, total 223.5GB)'
    send_event PROBLEM 1704067200 '{EVENT.RECOVERY.TIMESTAMP}'
    [[ "$output" == *"zabbix-alert: Disk almost full: node-01 /home is over 90% used since 08:00." ]]
    send_event RECOVERY 1704067200 1704070800
    [[ "$output" == *"zabbix-alert: Disk space recovered: node-01 /home has enough free space since 09:00 (problem since 2024-01-01 08:00)." ]]
}
