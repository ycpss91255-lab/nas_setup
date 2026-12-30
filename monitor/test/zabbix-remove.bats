#!/usr/bin/env bats

setup() {
    D="$BATS_TEST_TMPDIR"
    export LOGIN_RETRY_DELAY=0 LOGIN_TRIES=2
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
assert not find('host.massremove') and not find('host.update')
assert len(find('host.massadd'))==1
link=find('host.massadd')[0]
assert link['hosts']==[{'hostid':'18'}] and link['templates']==[{'templateid':'20'}]"
}

@test "provision remove 只刪除 LDAP 使用者並在執行一次後結束" {
    export FAKE_OBJECTS='{
        "userdirectory":[{"userdirectoryid":"4","name":"LDAP"},{"userdirectoryid":"7","name":"other"}],
        "user":[{"userid":"1","username":"Admin","userdirectoryid":"0"},
                {"userid":"21","username":"alice","userdirectoryid":"4","role":{},"usrgrps":[]},
                {"userid":"22","username":"bob","userdirectoryid":"7","role":{},"usrgrps":[]},
                {"userid":"23","username":"zbx-provision","userdirectoryid":"0"}]
    }'
    run_remove provision
    q "assert sorted(i for batch in find('user.delete') for i in batch)==['21']
assert find('userdirectory.get')[0]['filter']=={'name':'LDAP'}
methods=[c['method'] for c in d['calls']]
assert methods.index('apiinfo.version') < methods.index('user.login')
assert not find('user.provision')"
    [[ "$output" == *"removed 1 LDAP"* ]]
}

@test "alert remove 已連結兩個範本時不改動伺服器" {
    export FAKE_OBJECTS='{
        "host":[{"hostid":"18","host":"Zabbix server","parentTemplates":[{"templateid":"19"},{"templateid":"20"}]}],
        "template":[{"templateid":"19","host":"Zabbix server health"},{"templateid":"20","host":"Linux by Zabbix agent"}]
    }'
    run_remove alert
    q "assert not find('host.massremove') and not find('host.massadd') and not find('host.update')"
}

check_default_login() {
    export FAKE_OBJECTS='{"user":[{"userid":"1","username":"Admin","userdirectoryid":"0"}]}'
    FAKE_PASSWORDS="$(python3 -c 'import json,runpy
print(json.dumps([runpy.run_path("/repo/monitor/zabbix/zabbix-setup.py")["DEFAULT_ADMIN_PASSWORD"]]))')"
    export FAKE_PASSWORDS
    run_remove "$1"
    q "import os
logins=find('user.login')
assert all(p['username']=='Admin' for p in logins)
assert [p['password'] for p in logins]==[open('$D/admin_password').read()] + json.loads(os.environ['FAKE_PASSWORDS'])
assert not any('passwd' in p or 'current_passwd' in p for p in find('user.update'))
assert find('$2')"
}

@test "setup remove 尚未套用時改用預設密碼登入且不改密碼" {
    check_default_login setup authentication.update
}

@test "alert remove 尚未套用時改用預設密碼登入且不改密碼" {
    check_default_login alert action.get
}

@test "provision remove 尚未套用時改用預設密碼登入且不改密碼" {
    check_default_login provision userdirectory.get
}

check_bad_args() {
    local script="/repo/monitor/zabbix/zabbix-$1.py"
    shift
    run timeout 3 python3 /repo/monitor/test/zabbix-fake.py "$script" "$D/out.json" "$@"
    [ "$status" -eq 0 ]
    [[ "$output" == *usage:* ]]
    python3 -c "import json
d=json.load(open('$D/out.json'))
assert d['exit']!=0 and not d['calls'], d"
}

@test "setup 參數錯誤時顯示用法且不呼叫 API" {
    check_bad_args setup remvoe
    check_bad_args setup --help
    check_bad_args setup remove extra
}

@test "provision 參數錯誤時顯示用法且不呼叫 API" {
    check_bad_args provision remvoe
    check_bad_args provision --help
    check_bad_args provision remove extra
}

check_login_retries() {
    export LOGIN_TRIES=4 FAKE_LOGIN_FAILS=2
    FAKE_PASSWORDS="$(python3 -c "import json; print(json.dumps([open('$D/admin_password').read()]))")"
    export FAKE_PASSWORDS
    run_remove "$1"
    q "attempts=[p['password'] for p in find('user.login')]
assert len(attempts)==3 and attempts[0]==attempts[2]!=attempts[1]"
    export FAKE_PASSWORDS='[]'
    run_remove "$1"
    [[ "$output" == *"error: Admin login failed"* && "$output" != *Traceback* ]]
    q "attempts=[p['password'] for p in find('user.login')]
assert len(attempts)==4 and attempts==attempts[:2]*2 and attempts[0]!=attempts[1]" 1
}

@test "alert remove 鎖定解除後重試登入，達上限時報錯" {
    check_login_retries alert
}

@test "provision remove 鎖定解除後重試登入，達上限時報錯" {
    check_login_retries provision
}

check_secret_error() {
    run_remove provision
    [[ "$output" == *"error: $D/admin_password is $1"* && "$output" != *Traceback* ]]
    q "assert not find('user.login')" 1
}

@test "provision remove 缺少密碼、空檔或目錄時報錯" {
    rm "$D/admin_password"
    check_secret_error "missing or empty"
    : > "$D/admin_password"
    check_secret_error "missing or empty"
    rm "$D/admin_password"
    mkdir "$D/admin_password"
    check_secret_error "a directory, not a file"
}
