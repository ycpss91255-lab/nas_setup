#!/usr/bin/env bats

setup() {
    D="$BATS_TEST_TMPDIR"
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
assert d['exit']==0, d
def find(m):
    return [c['params'] for c in d['calls'] if c['method']==m]
$1"
}

@test "alert remove 刪除動作、媒體類型與受管主機,保留未受管主機及其群組" {
    export FAKE_OBJECTS='{
        "action":[{"actionid":"11","name":"Lab syslog: DNS, agent, uplink"},{"actionid":"12","name":"other"}],
        "mediatype":[{"mediatypeid":"13","name":"Lab syslog"},{"mediatypeid":"14","name":"other"}],
        "hostgroup":[{"groupid":"15","name":"Services"}],
        "host":[{"hostid":"16","host":"Lab DNS","hostgroups":[{"groupid":"15"}],"tags":[{"tag":"managed-by","value":"zabbix-alert"}]},
                {"hostid":"17","host":"NAS","hostgroups":[{"groupid":"15"}],"tags":[{"tag":"managed-by","value":"other"}]}],
        "template":[]
    }'
    run_remove alert
    q "assert find('action.delete')==[['11']]
assert find('mediatype.delete')==[['13']]
assert find('host.delete')==[['16']]
assert not find('hostgroup.delete')"
    [[ "$output" == *NAS* ]]
    [[ "$output" == *"alert remove done" ]]
}

@test "alert remove 刪除受管 NAS 後清空的群組並還原伺服器範本連結" {
    export FAKE_OBJECTS='{
        "hostgroup":[{"groupid":"15","name":"Services"}],
        "host":[{"hostid":"17","host":"NAS","hostgroups":[{"groupid":"15"}],"tags":[{"tag":"managed-by","value":"zabbix-alert"}]},
                {"hostid":"18","host":"Zabbix server","hostgroups":[],"parentTemplates":[{"templateid":"19"}]}],
        "template":[{"templateid":"19","host":"Zabbix server health"},{"templateid":"20","host":"Linux by Zabbix agent"}]
    }'
    run_remove alert
    q "assert find('host.delete')==[['17']]
assert find('hostgroup.delete')==[['15']]
assert not find('template.delete')
unlink=find('host.massremove')[0]
assert unlink['hostids']==['18'] and (unlink.get('templateids_clear') or unlink.get('templateids'))==['19']
link=find('host.massadd')[0]
assert link['hosts']==[{'hostid':'18'}] and link['templates']==[{'templateid':'20'}]"
}

@test "provision remove 只刪除 LDAP 使用者並在執行一次後結束" {
    export FAKE_OBJECTS='{
        "user":[{"userid":"1","username":"Admin","userdirectoryid":"0"},
                {"userid":"21","username":"alice","userdirectoryid":"4","role":{},"usrgrps":[]},
                {"userid":"22","username":"bob","userdirectoryid":"7","role":{},"usrgrps":[]},
                {"userid":"23","username":"zbx-provision","userdirectoryid":"0"}]
    }'
    run_remove provision
    q "assert sorted(i for batch in find('user.delete') for i in batch)==['21','22']
assert not find('user.provision')"
    [[ "$output" =~ (^|[^0-9])2([^0-9]|$) ]]
}
