#!/usr/bin/env bats

setup() {
    D="$BATS_TEST_TMPDIR"
    export SECRETS_DIR="$D/secrets" ZBX_URL=http://192.0.2.10/api_jsonrpc.php
    mkdir -p "$SECRETS_DIR"
    printf 'Fake-Password-12345\n' > "$SECRETS_DIR/admin_password"
}

rename_zbx() {
    export FAKE_HOSTS="$1"
    shift
    run python3 /repo/monitor/test/zabbix-fake.py /repo/monitor/zabbix/zabbix-rename-host.py "$D/out.json" node-1 node-2 "$@"
    echo "$output"
}

check_calls() {
    python3 - "$D/out.json" "$1" <<'PY'
import json, sys
calls = json.load(open(sys.argv[1]))["calls"]
assert any(c["method"] == "user.login" and c["params"] == {
    "username": "Admin", "password": "Fake-Password-12345"} for c in calls), calls
assert any(c["method"] == "host.get" for c in calls), calls
writes = [c for c in calls if c["method"] not in ("host.get", "user.login", "user.logout", "apiinfo.version")]
expected = [{"method": "host.update", "params": {"hostid": "731", "host": "node-2", "name": "node-2"}}]
assert writes == (expected if sys.argv[2] == "update" else []), writes
PY
}

@test "Zabbix:改名沿用原 hostid，同時更新 host 和 name" {
    rename_zbx '{"node-1":"731","node-10":"932"}'
    [ "$status" -eq 0 ]
    [[ "$output" == *hostid=731* ]]
    check_calls update
}

@test "Zabbix:只剩新名就成功，不再更新" {
    rename_zbx '{"node-2":"852"}'
    [ "$status" -eq 0 ]
    [[ "$output" == *hostid=852* ]]
    check_calls readonly
}

@test "Zabbix:新舊名稱都在就停" {
    rename_zbx '{"node-1":"731","node-2":"852"}'
    [ "$status" -ne 0 ]
    check_calls readonly
}

@test "Zabbix:新舊名稱都不存在就停" {
    rename_zbx '{"node-10":"932"}'
    [ "$status" -ne 0 ]
    check_calls readonly
}

@test "Zabbix:--check 印出目前名稱與 hostid，不改主機" {
    rename_zbx '{"node-1":"731"}' --check
    [ "$status" -eq 0 ]
    [[ "$output" == *host=node-1* && "$output" == *hostid=731* ]]
    check_calls readonly
}

@test "Zabbix:--expected-hostid 一致才更新原主機" {
    rename_zbx '{"node-1":"731"}' --expected-hostid 731
    [ "$status" -eq 0 ]
    check_calls update
}

@test "Zabbix:--expected-hostid 不符時舊名與已改名主機都拒絕且不寫入" {
    for name in node-1 node-2; do
        rename_zbx "{\"$name\":\"852\"}" --expected-hostid 731
        [ "$status" -ne 0 ]
        [[ "$output" == *hostid* ]]
        check_calls readonly
    done
}

@test "Zabbix：--exporter-host 只更新指定巨集，已是 IP 時不寫入" {
    for value in node-1.lab.example 192.0.2.21; do
        export FAKE_EXPORTER_HOST="$value"
        rename_zbx '{"node-1":"731"}' --expected-hostid 731 --exporter-host 192.0.2.21
        [ "$status" -eq 0 ]
        python3 - "$D/out.json" "$value" <<'PY'
import json, sys
calls = json.load(open(sys.argv[1]))["calls"]
writes = [c for c in calls if c["method"] not in ("host.get", "user.login", "user.logout")]
expected = [{"method": "usermacro.update", "params": {"hostmacroid": "82", "value": "192.0.2.21"}}]
assert writes == ([] if sys.argv[2] == "192.0.2.21" else expected), writes
PY
    done
}
