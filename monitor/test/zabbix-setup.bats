#!/usr/bin/env bats

setup() {
    D="$(mktemp -d)"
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

@test "setup 未套用時 remove 零寫入" {
    run_setup remove
    [ "$status" -eq 0 ]
    q "assert d['exit']==0 and not calls"
}

@test "setup 重跑後還原完整設定，只刪新目錄的 JIT 帳號" {
    write_team
    export FAKE_ROUNDTRIP=1 FAKE_JIT=1
    export FAKE_OBJECTS='{
      "hostgroup":[{"groupid":"11","name":"Nodes/lab"},{"groupid":"12","name":"Other"}],
      "host":[{"hostid":"13","host":"node-1","hostgroups":[{"groupid":"11"},{"groupid":"12"}],
               "parentTemplates":[{"templateid":"14"}],"macros":[{"macro":"{$NODE_EXPORTER_HOST}","value":"old"}]},
              {"hostid":"15","host":"untouched","hostgroups":[{"groupid":"11"}],"parentTemplates":[],"macros":[]}],
      "userdirectory":[{"userdirectoryid":"16","name":"Other"}],
      "user":[{"userid":"1","username":"Admin","userdirectoryid":"0"},{"userid":"17","username":"other","userdirectoryid":"16"}],
      "authentication":{"ldap_auth_enabled":"1","ldap_userdirectoryid":"16","disabled_usrgrpid":"9","jit_provision_interval":"8h"},
      "housekeeping":{"hk_history_global":"1","hk_history":"20d","hk_trends":"180d"},
      "dashboard":[{"dashboardid":"1","name":"Custom","private":"1","users":[{"userid":"17","permission":"2"}],
        "userGroups":[{"usrgrpid":"9","permission":"2"}],"pages":[{"name":"Original","widgets":[{"type":"clock","fields":[{"name":"time_type","type":"0","value":"1"}]}]}]},
        {"dashboardid":"18","name":"Nodes: manual"},{"dashboardid":"19","name":"Nodes: team","pages":[{"widgets":[]}]}],
      "usergroup":[{"usrgrpid":"9","name":"Disabled"},{"usrgrpid":"20","name":"LDAP manual"},
        {"usrgrpid":"21","name":"LDAP team","gui_access":"2","users_status":"1","hostgroup_rights":[]}],
      "role":[{"roleid":"22","name":"Read-only user","type":"1","rules":{"api.access":"1"}}]}'
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==0 and len(find('authentication.update'))==3
assert d['initial']==d['state'], d['state']
assert d['applied']['dashboard'][0]['name']=='Nodes overview'
assert d['applied']['token_exists']
assert ['88'] in find('user.delete')
methods=[c['method'] for c in calls[d['remove_start']:]]
assert methods.index('authentication.update') < methods.index('userdirectory.delete')"
    [ ! -e "$SECRETS_DIR/state/setup.json" ]
}

@test "setup remove 將儀表板改指向同主機重建的監控項與圖形" {
    write_team
    export FAKE_ROUNDTRIP=1
    export FAKE_OBJECTS='{
      "item":[{"itemid":"21","hostid":"11","key_":"system.uptime"}],
      "graph":[{"graphid":"22","hosts":[{"hostid":"11"}],"name":"CPU"}],
      "dashboard":[{"dashboardid":"1","name":"Global view","pages":[{"name":"Original","widgets":[
        {"type":"item","fields":[{"type":"4","name":"itemid.0","value":"21"},{"type":"0","name":"rf_rate","value":"60"}]},
        {"type":"graph","fields":[{"type":"6","name":"graphid.0","value":"22"}]}]}]}]}'
    export FAKE_REPLACE='{
      "item":[{"itemid":"30","hostid":"12","key_":"system.uptime"},{"itemid":"31","hostid":"11","key_":"system.uptime"}],
      "graph":[{"graphid":"32","hosts":[{"hostid":"11"}],"name":"CPU"},{"graphid":"33","hosts":[{"hostid":"12"}],"name":"CPU"}]}'
    run_setup
    [ "$status" -eq 0 ]
    q "expected=d['initial']['dashboard']
widgets=expected[0]['pages'][0]['widgets']
widgets[0]['fields'][0]['value']='31'
widgets[1]['fields'][0]['value']='32'
assert d['exit']==0 and d['state']['dashboard']==expected, d['state']['dashboard']"
}

@test "setup 失敗後可以還原已寫入的部分" {
    write_team
    export FAKE_ROUNDTRIP=1 FAKE_FAIL=dashboard.create
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['failure']=='injected failure' and d['applied']!=d['initial']
assert d['state']==d['initial'] and d['exit']==0"
}

@test "setup 舊版已套用時不建立基準，remove 零寫入" {
    write_team
    export FAKE_OBJECTS='{"user":[{"username":"zbx-provision","userid":"7","userdirectoryid":"0"}]}'
    export FAKE_ROUNDTRIP=1
    run_setup
    [ "$status" -eq 0 ]
    [[ "$output" == *warning* ]]
    q "assert d['exit']==0 and not calls[d['remove_start']:]"
}

@test "setup 未知參數照常套用並以 0600 記錄" {
    write_team
    run_setup unknown
    [ "$status" -eq 0 ]
    q "assert d['exit']==0 and find('dashboard.update')"
    [ "$(stat -c %a "$SECRETS_DIR/state/setup.json")" = 600 ]
}

@test "setup 還原既有同名目錄，不刪除其帳號" {
    write_team
    export FAKE_ROUNDTRIP=1
    export FAKE_OBJECTS='{
      "userdirectory":[{"userdirectoryid":"16","name":"LDAP","idp_type":"1","host":"ldaps://example.test",
        "port":"636","base_dn":"dc=example","search_attribute":"cn","bind_dn":"cn=reader,dc=example",
        "start_tls":"0","group_basedn":"dc=example","group_name":"cn","group_member":"member",
        "group_filter":"(member=%{user})","user_username":"uid","provision_status":"1",
        "provision_groups":[{"name":"example","roleid":"1","user_groups":[{"usrgrpid":"9"}]}]}],
      "user":[{"userid":"1","username":"Admin","userdirectoryid":"0"},{"userid":"17","username":"other","userdirectoryid":"16"}]}'
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==0 and d['initial']==d['state']
assert len(find('userdirectory.update'))==3 and not find('userdirectory.delete')
assert 'bind_password' not in find('userdirectory.update')[-1]"
}

@test "setup remove 失敗保留原始狀態檔" {
    write_team
    export FAKE_ROUNDTRIP=1 FAKE_FAIL=token.delete SETUP_STATE="$D/custom.json"
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==1 and find('token.delete')"
    [ -s "$SETUP_STATE" ]
}
