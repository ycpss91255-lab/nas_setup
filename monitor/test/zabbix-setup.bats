#!/usr/bin/env bats

setup() {
    D="$BATS_TEST_TMPDIR"
    mkdir -p "$D/secrets"
    printf 'Quite-Long-Pw-98765' > "$D/secrets/admin_password"
    printf 'bind' > "$D/secrets/ldap_bind_password"
    export ACCESS_FILE="$D/access" NODES_FILE="$D/nodes.yml" SECRETS_DIR="$D/secrets"
    export LDAP_HOST=192.0.2.10 LDAP_BASE_DN=dc=example,dc=com LDAP_BIND_USER=reader
}

run_setup() {
    run python3 /repo/monitor/test/zabbix-fake.py /repo/monitor/zabbix/zabbix-setup.py "$D/out.json" "$@"
}

q() {
    python3 -c "import json,sys
d=json.load(open('$D/out.json'))
calls=d['calls']
def find(m, **kw):
    return [c['params'] for c in calls if c['method']==m and all(c['params'].get(k)==v for k,v in kw.items())]
def fields(widget, prefix):
    return [f['value'] for f in widget['fields'] if f['name'].startswith(prefix)]
$1"
}

write_team() {
    printf 'admins lab-admins super\nlab lab-users node-.*\nteam team-a - dashboard\n' > "$ACCESS_FILE"
    cat > "$NODES_FILE" <<'YML'
- targets: ['192.0.2.21:9100']
  labels: {host: node-1}
- targets: ['192.0.2.22:9100']
  labels: {host: big-1, gpu: nvidia, access: team}
YML
}

@test "LDAP_PORT 改成 10636 仍用 LDAPS,不開 StartTLS" {
    write_team
    export LDAP_PORT=10636
    run_setup
    [ "$status" -eq 0 ]
    q "directory=find('userdirectory.create')[0]
assert directory['host']=='ldaps://192.0.2.10', directory['host']
assert directory['port']=='10636', directory['port']
assert directory['start_tls']=='0', directory['start_tls']"
}

@test "nodes.yml 的 access 標籤把主機放進 Nodes/<名稱>,不放 unassigned" {
    write_team
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==0, d['exit']
g=d['groups']
h=find('host.create', host='big-1')[0]
assert [x['groupid'] for x in h['groups']]==[g['Nodes/team']], h['groups']
h=find('host.create', host='node-1')[0]
assert [x['groupid'] for x in h['groups']]==[g['Nodes/lab']], h['groups']"
}

@test "access 的主機欄是 - 時只靠 nodes.yml 標籤,user group 對該 host group 唯讀" {
    write_team
    run_setup
    q "g=d['groups']
u=find('usergroup.create', name='LDAP team')[0]
assert u['hostgroup_rights']==[{'id': g['Nodes/team'], 'permission': '2'}], u
m=[x for x in find('userdirectory.create')[0]['provision_groups'] if x['name']=='team-a']
assert m and m[0]['user_groups']==[{'usrgrpid': d['usergroups']['LDAP team']}], m"
}

@test "dashboard 欄位建立該群組專屬、只分享唯讀給該 user group 的儀表板" {
    write_team
    run_setup
    q "g=d['groups']
ds=find('dashboard.create', name='Nodes: team')
assert len(ds)==1, ds
b=ds[0]
assert b['private']=='1' and b['users']==[], b
assert b['userGroups']==[{'usrgrpid': d['usergroups']['LDAP team'], 'permission': '2'}], b['userGroups']
ws=b['pages'][0]['widgets']
assert {w['type'] for w in ws}=={'tophosts','problems'}, ws
for w in ws:
    assert fields(w, 'groupids.')==[g['Nodes/team']], w['fields']
top=[w for w in ws if w['type']=='tophosts'][0]
items=set(fields(top, 'columns.') )
for name in ('CPU utilization','Memory utilization','FS [/]: Space: Used, in %','GPU utilization','GPU temperature','GPU power'):
    assert name in items, name"
}

@test "沒有 dashboard 欄位的群組不另外建立儀表板" {
    write_team
    run_setup
    q "names=[p['name'] for p in find('dashboard.create')]
assert names==['Nodes: team'], names"
}

@test "群組儀表板已存在時更新,不重複建立" {
    write_team
    export FAKE_DASHBOARDS='{"Nodes: team": "77"}'
    run_setup
    q "assert not find('dashboard.create'), find('dashboard.create')
u=find('dashboard.update', dashboardid='77')
assert len(u)==1 and u[0]['userGroups']==[{'usrgrpid': d['usergroups']['LDAP team'], 'permission': '2'}], u"
}

@test "總覽儀表板也包含只靠標籤的 host group" {
    write_team
    run_setup
    q "g=d['groups']
b=find('dashboard.update', dashboardid='1')[0]
for w in b['pages'][0]['widgets']:
    assert sorted(fields(w, 'groupids.'))==sorted([g['Nodes/lab'], g['Nodes/team']]), w['fields']"
}

@test "nodes.yml 的 access 標籤寫了不存在的名稱時停下" {
    write_team
    sed -i 's/access: team/access: nobody/' "$NODES_FILE"
    run_setup
    q "assert d['exit']==1, d['exit']
assert not find('host.create')"
    [[ "$output" == *nobody* ]]
}

@test "super 那行不能加 dashboard" {
    write_team
    printf 'admins lab-admins super dashboard\n' > "$ACCESS_FILE"
    run_setup
    q "assert d['exit']==1, d['exit']"
}

@test "access 原本三欄的寫法照舊" {
    printf 'admins lab-admins super\nlab lab-users node-.*\n' > "$ACCESS_FILE"
    printf -- "- targets: ['192.0.2.21:9100']\n  labels: {host: node-1}\n" > "$NODES_FILE"
    run_setup
    q "assert d['exit']==0, d['exit']
g=d['groups']
assert set(g)=={'Nodes/lab','Nodes/unassigned'}, g
assert [p['name'] for p in find('dashboard.create')]==[]
u=find('usergroup.create', name='LDAP admins')[0]
assert u['hostgroup_rights']==[], u"
}

@test "zabbix 的測試檔沒有註解" {
    found="$(grep -nE '(^|[[:space:]])#([[:space:]]|$)' /repo/monitor/test/zabbix-fake.py /repo/monitor/zabbix/zabbix-setup.py || true)"
    [ -z "$found" ] || { echo "$found"; false; }
}

@test "setup remove 不需 access 或 nodes.yml,只刪除建立的物件並恢復內部驗證" {
    export FAKE_OBJECTS='{
        "dashboard":[{"dashboardid":"1","name":"Nodes overview"},{"dashboardid":"11","name":"Nodes: lab"}],
        "token":[{"tokenid":"12","userid":"13","name":"provision"},{"tokenid":"90","userid":"1","name":"other"}],
        "user":[{"userid":"13","username":"zbx-provision","userdirectoryid":"0"},
                {"userid":"1","username":"Admin","userdirectoryid":"0"},
                {"userid":"24","username":"alice","userdirectoryid":"16"},
                {"userid":"25","username":"bob","userdirectoryid":"91"}],
        "usergroup":[{"usrgrpid":"14","name":"API service"},{"usrgrpid":"15","name":"LDAP lab"},{"usrgrpid":"9","name":"Disabled"}],
        "userdirectory":[{"userdirectoryid":"16","name":"LDAP"},{"userdirectoryid":"91","name":"other","provision_status":"0"}],
        "role":[{"roleid":"17","name":"Provisioner"},{"roleid":"18","name":"Read-only user"},{"roleid":"3","name":"Super admin"}],
        "hostgroup":[{"groupid":"19","name":"Nodes/lab"},{"groupid":"92","name":"Services"}],
        "host":[{"hostid":"20","host":"node-1","hostgroups":[{"groupid":"19"}]},
                {"hostid":"93","host":"NAS","hostgroups":[{"groupid":"92"}]}],
        "template":[{"templateid":"21","host":"Node extras by Prom"},{"templateid":"22","host":"GPU NVIDIA by Prom"},
                    {"templateid":"23","host":"GPU Jetson by Prom"},{"templateid":"94","host":"Linux by Prom"}]
    }'
    run_setup remove
    [ "$status" -eq 0 ]
    q "assert d['exit']==0, d
assert find('user.login', username='Admin')
expected={'dashboard':['11'], 'token':['12'], 'user':['13','24'], 'usergroup':['14','15'],
          'userdirectory':['16'], 'role':['17','18'], 'host':['20'], 'hostgroup':['19'], 'template':['21','22','23']}
for obj, ids in expected.items():
    deleted=sorted(i for batch in find(obj+'.delete') for i in batch)
    assert deleted==ids, (obj, deleted)
disable=find('authentication.update', authentication_type='0', ldap_auth_enabled='0', ldap_jit_status='0')[0]
assert disable['ldap_userdirectoryid']=='0' and 'disabled_usrgrpid' not in disable
assert find('authentication.update')==[disable, {'disabled_usrgrpid':'0'}]
methods=[c['method'] for c in calls]
end=methods.index('userdirectory.delete')
reset=calls.index({'method':'authentication.update','params':{'disabled_usrgrpid':'0'}})
for method, field in [('userdirectory.get','provision_status'), ('authentication.get','saml_jit_status')]:
    assert any(c['method']==method and field in c['params']['output'] for c in calls[end+1:reset])
start=calls.index({'method':'authentication.update','params':disable})
reads=[i for i,c in enumerate(calls) if c['method']=='user.get' and 'username' not in c['params'].get('filter', {})]
deletes=[i for i,c in enumerate(calls) if c['method']=='user.delete' and set(c['params']) & {'24','25'}]
assert any(start < i < min(deletes) for i in reads), methods
assert max(deletes) < methods.index('userdirectory.delete') < methods.index('usergroup.delete') < methods.index('role.delete'), methods
assert not find('user.update')"
    [[ "$output" == *"remove done" ]]
}

@test "setup remove 在尚未套用設定時不建立任何物件" {
    write_team
    run_setup remove
    [ "$status" -eq 0 ]
    q "assert d['exit']==0, d['exit']
assert not [c for c in calls if c['method'].endswith('.create')]"
}

@test "setup remove 即使沒有 LDAP 目錄也重設驗證與歷程資料設定" {
    run_setup remove
    [ "$status" -eq 0 ]
    q "assert d['exit']==0
assert not find('userdirectory.delete')
assert find('authentication.update', authentication_type='0', ldap_auth_enabled='0',
            ldap_jit_status='0', ldap_userdirectoryid='0')
assert find('authentication.update')[-1]=={'disabled_usrgrpid':'0'}
assert find('housekeeping.update', hk_history_global='0', hk_trends_global='0')"
}

@test "setup remove 刪除 provision token 檔案" {
    mkdir -p "$SECRETS_DIR/provision"
    printf generated > "$SECRETS_DIR/provision/token"
    run_setup remove
    [ "$status" -eq 0 ]
    q "assert d['exit']==0"
    [ ! -e "$SECRETS_DIR/provision/token" ]
}

@test "setup 套用再移除後還原 Global view、驗證與歷程資料設定" {
    write_team
    export FAKE_ROUNDTRIP=1
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==0
before, applied, after=d['initial'], d['applied'], d['state']
def names(state):
    return {b['dashboardid']: b['name'] for b in state['dashboards']}
assert names(before)=={'1':'Global view'}
assert names(applied)['1']=='Nodes overview' and 'Nodes: team' in names(applied).values()
assert names(after)==names(before), names(after)
for section in ('authentication','housekeeping','hostgroup','host','template','role','usergroup',
                'user','token','userdirectory'):
    assert applied[section]!=before[section]
    assert after[section]==before[section], after[section]
assert not before['token_exists'] and applied['token_exists'] and not after['token_exists']
for page in after['dashboards'][0]['pages']:
    for widget in page['widgets']:
        for f in widget.get('fields', []):
            assert not f['name'].startswith(('groupids.', 'templateids.')), f"
    [ ! -e "$SECRETS_DIR/provision/token" ]
}

@test "setup remove 其他目錄仍佈建或 SAML JIT 啟用時保留停用帳號群組" {
    for FAKE_OBJECTS in \
        '{"authentication":{"disabled_usrgrpid":"9"},"userdirectory":[{"userdirectoryid":"91","name":"other","provision_status":"1"}]}' \
        '{"authentication":{"disabled_usrgrpid":"9","saml_jit_status":"1"}}'; do
        export FAKE_OBJECTS
        run_setup remove
        [ "$status" -eq 0 ]
        q "assert d['exit']==0
assert d['state']['authentication']['disabled_usrgrpid']=='9'
assert all('disabled_usrgrpid' not in p for p in find('authentication.update'))"
    done
}
