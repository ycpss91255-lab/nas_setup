#!/usr/bin/env bats

setup() {
    D="$BATS_TEST_TMPDIR"
    export LOGIN_RETRY_DELAY=0 LOGIN_TRIES=2
    export ALERT_STATE="$D/alert.json"
    export SECRETS_DIR="$D" TOKEN_FILE="$D/token" ALERT_CONFIG="$D/alert.env"
    printf 'Quite-Long-Pw-98765' > "$D/admin_password"
    printf 'generated' > "$TOKEN_FILE"
}

run_remove() {
    run timeout 5 python3 /repo/monitor/test/zabbix-fake.py "/repo/monitor/zabbix/zabbix-$1.py" "$D/out.json" remove
    [ "$status" -eq 0 ]
}

q() {
    python3 -c "import json
d=json.load(open('$D/out.json'))
assert d['exit']==${2:-0}, d['exit']
def find(m):
    return [c['params'] for c in d['calls'] if c['method']==m]
$1"
}

run_script() {
    local script="$1"
    shift
    run timeout 5 python3 /repo/monitor/test/zabbix-fake.py "/repo/monitor/zabbix/zabbix-$script.py" "$D/out.json" "$@"
    [ "$status" -eq 0 ]
}

@test "alert 和 provision 未套用就 remove 不呼叫 API" {
    for script in alert provision; do
        run_remove "$script"
        q "assert not d['calls']"
    done
}

@test "alert 重跑後還原既有動作、媒體、空群組及未連 agent 的主機" {
    export FAKE_ROUNDTRIP=1
    printf 'SYSLOG_HOST=192.0.2.1\nNAS_ADDRESS=192.0.2.2\n' > "$ALERT_CONFIG"
    export FAKE_OBJECTS='{
      "hostgroup":[{"groupid":"5","name":"Services"}],
      "host":[{"hostid":"6","host":"Zabbix server","parentTemplates":[]}],
      "template":[{"templateid":"7","host":"Zabbix server health"},{"templateid":"8","host":"Linux by Zabbix agent"}],
      "action":[{"actionid":"9","name":"Lab syslog: DNS, agent, uplink","eventsource":"0","status":"1","esc_period":"2h",
        "pause_symptoms":"0","pause_suppressed":"0","filter":{"evaltype":"0","conditions":[]},"operations":[{"operationtype":"1"}],"recovery_operations":[]}],
      "mediatype":[{"mediatypeid":"10","name":"Lab syslog","type":"1","status":"1","exec_path":"old.sh","maxattempts":"1","attempt_interval":"5s",
        "parameters":[{"sortorder":"0","value":"old"}],"message_templates":[{"eventsource":"0","recovery":"0","message":"old"}]}]}'
    run_script alert nas self syslog
    q "assert len(find('action.update'))==3 and d['initial']==d['state'], d['state']
assert len(find('host.massadd'))==1 and len(find('host.massremove'))==1
assert not find('hostgroup.delete')"
    [ ! -e "$ALERT_STATE" ]
}

@test "alert remove 只接回實際解除的範本，不讀修改後的設定" {
    export FAKE_ROUNDTRIP=1 FAKE_CHANGE_CONFIG=1
    export FAKE_OBJECTS='{"host":[{"hostid":"6","host":"Zabbix server","parentTemplates":[{"templateid":"7"},{"templateid":"8"}]}],
      "template":[{"templateid":"7","host":"Zabbix server health"},{"templateid":"8","host":"Linux by Zabbix agent"},{"templateid":"9","host":"Other"}]}'
    run_script alert self
    q "assert len(find('host.massremove'))==1 and d['initial']==d['state']"
}

@test "alert 舊版已套用時不建立基準，remove 零寫入" {
    export FAKE_ROUNDTRIP=1
    export FAKE_OBJECTS='{"action":[{"actionid":"9","name":"Lab syslog: DNS, agent, uplink","filter":{"conditions":[{"value":"Lab uplink down"}]}}]}'
    printf 'SYSLOG_HOST=192.0.2.1\n' > "$ALERT_CONFIG"
    run_script alert syslog
    [[ "$output" == *warning* ]]
    q "assert not d['calls'][d['remove_start']:]"
}

@test "alert 缺少狀態目錄仍完成套用" {
    export ALERT_STATE="$D/missing/state.json"
    printf 'SYSLOG_HOST=192.0.2.1\n' > "$ALERT_CONFIG"
    run_script alert syslog
    [[ "$output" == *warning* ]]
    q "assert find('action.create')"
    [ ! -e "$ALERT_STATE" ]
}

@test "provision 未知參數照常執行同步" {
    run_script provision unknown
    q "assert find('user.get') and d['sleeps']"
}

@test "alert 一般登入每次失敗後都等待，含最後一次" {
    export FAKE_LOGIN_FAILS=2 LOGIN_RETRY_DELAY=7
    run_script alert self
    q "assert len(find('user.login'))==2 and d['sleeps']==[7,7]" 1
}

@test "alert 建立動作失敗後可移除已建立的媒體" {
    export FAKE_ROUNDTRIP=1 FAKE_FAIL=action.create
    printf 'SYSLOG_HOST=192.0.2.1\n' > "$ALERT_CONFIG"
    run_script alert syslog
    q "assert d['failure']=='injected failure'
assert find('mediatype.delete') and not find('action.delete')
assert d['initial']==d['state']"
}
