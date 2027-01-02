#!/usr/bin/env bats

setup() {
    D="$(mktemp -d)"
    mkdir -p "$D/secrets" "$D/state"
    export SETUP_STATE="$D/state/setup.json"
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

@test "網頁每天更新一次 LDAP 權限作為備援" {
    write_team
    run_setup
    [ "$status" -eq 0 ]
    q "updates=find('authentication.update')
assert updates[-1]['jit_provision_interval']=='1d', updates"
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

@test "一般使用者的唯讀角色關閉 Monitoring → Problems" {
    write_team
    run_setup
    q "rules=find('role.create', name='Read-only user')[0]['rules']
ui={u['name']:u['status'] for u in rules['ui']}
assert ui['monitoring.problems']=='0', ui
for name in ('monitoring.dashboard','monitoring.hosts','monitoring.latest_data'):
    assert ui[name]=='1', ui"
}

@test "一般使用者的唯讀角色只停用 Problems、Top triggers 區塊,其他照舊" {
    write_team
    run_setup
    q "rules=find('role.create', name='Read-only user')[0]['rules']
mods={m['moduleid']:m['status'] for m in rules['modules']}
for mid in ('1','7'):
    assert mods.get(mid)=='0', mods
for mid in ('2','3','4','5','6','8','9','10','11','12','13','14','15','16','17','18'):
    assert mods.get(mid,'1')=='1', mods
assert rules['modules.default_access']=='1', rules"
}

@test "一般使用者的唯讀角色不能建立或編輯儀表板" {
    write_team
    run_setup
    q "rules=find('role.create', name='Read-only user')[0]['rules']
acts={a['name']:a['status'] for a in rules['actions']}
assert acts.get('edit_dashboards')=='0', acts
assert rules['actions.default_access']=='0', rules"
}

@test "唯讀角色已存在時更新也關閉 edit_dashboards" {
    write_team
    export FAKE_ROLES='{"Read-only user": "50"}'
    run_setup
    q "rules=find('role.update', roleid='50')[0]['rules']
acts={a['name']:a['status'] for a in rules['actions']}
assert acts.get('edit_dashboards')=='0', acts"
}

@test "共用儀表板沒有任何會顯示 problem 的元素" {
    write_team
    run_setup
    q "denied={'problems','problemsbysv','problemhosts','trigover','toptriggers','hostcard','hostnavigator','itemnavigator','topitems','itemcard','geomap','navtree','map'}
boards=find('dashboard.create')+find('dashboard.update')
assert boards, calls
for b in boards:
    for p in b['pages']:
        for w in p['widgets']:
            assert w['type'] not in denied, w
            if w['type']=='svggraph':
                assert not [f for f in w['fields'] if f['name']=='show_problems' and str(f['value'])!='0'], w"
}

@test "唯讀角色已存在時更新也只停用 Problems、Top triggers 區塊" {
    write_team
    export FAKE_ROLES='{"Read-only user": "50"}'
    run_setup
    q "assert not find('role.create', name='Read-only user')
rules=find('role.update', roleid='50')[0]['rules']
mods={m['moduleid']:m['status'] for m in rules['modules']}
for mid in ('1','7'):
    assert mods.get(mid)=='0', mods
for mid in ('2','3','4','5','6','8','9','10','11','12','13','14','15','16','17','18'):
    assert mods.get(mid,'1')=='1', mods"
}

@test "管理員仍對應 Super admin 角色,不改內建角色" {
    write_team
    run_setup
    q "m=[x for x in find('userdirectory.create')[0]['provision_groups'] if x['name']=='lab-admins']
assert m and m[0]['roleid']=='3', m
for role in find('role.update')+find('role.create'):
    assert role.get('roleid')!='3' and role.get('name') not in ('Super admin','Super admin role'), role"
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
assert {w['type'] for w in ws}=={'tophosts'}, ws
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
ws=b['pages'][0]['widgets']
assert {w['type'] for w in ws}=={'tophosts'}, ws
for w in ws:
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
      "template":[{"templateid":"10","host":"Linux by Prom"},{"templateid":"14","host":"Other"}],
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
    [ ! -e "$SETUP_STATE" ]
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

@test "setup 舊版已套用仍警告並建立基準，移除後還原服務帳號與同名 token" {
    write_team
    export FAKE_OBJECTS='{
      "user":[{"username":"Admin","userid":"1","userdirectoryid":"0"},
              {"username":"zbx-provision","userid":"7","userdirectoryid":"0","roleid":"1","usrgrps":[{"usrgrpid":"9"}]}],
      "token":[{"tokenid":"8","userid":"7","name":"provision","status":"0"}]}'
    export FAKE_ROUNDTRIP=1
    run_setup
    [ "$status" -eq 0 ]
    [[ "$output" == *"warning: previous installation without"* ]]
    q "assert d['exit']==0 and d['saved'] and d['initial']==d['state']
tokens=d['applied']['token']
assert len(tokens)==2 and tokens[0]['name']=='provision-disabled-8' and tokens[0]['status']=='1'
assert tokens[1]['name']=='provision' and tokens[1]['status']=='0'
assert all('8' not in ids for ids in find('token.delete'))"
}

@test "setup 未知參數照常套用並以 0600 記錄" {
    write_team
    run_setup unknown
    [ "$status" -eq 0 ]
    q "assert d['exit']==0 and find('dashboard.update')"
    [ "$(stat -c %a "$SETUP_STATE")" = 600 ]
}

existing_directory() {
    write_team
    export FAKE_ROUNDTRIP=1
    export FAKE_OBJECTS='{
      "userdirectory":[{"userdirectoryid":"16","name":"LDAP","idp_type":"1","host":"ldaps://example.test",
        "port":"636","base_dn":"dc=example","search_attribute":"cn","bind_dn":"uid=reader,ou=people,dc=example,dc=com","bind_password":"bind",
        "start_tls":"0","group_basedn":"dc=example","group_name":"cn","group_member":"member",
        "group_filter":"(member=%{user})","user_username":"uid","provision_status":"1",
        "provision_groups":[{"name":"example","roleid":"1","user_groups":[{"usrgrpid":"9"}]}]},
        {"userdirectoryid":"18","name":"Other","idp_type":"1",
         "provision_groups":[{"name":"elsewhere","roleid":"1","user_groups":[{"usrgrpid":"9"}]}]}],
      "user":[{"userid":"1","username":"Admin","userdirectoryid":"0"},{"userid":"17","username":"other","userdirectoryid":"16","roleid":"1","usrgrps":[{"usrgrpid":"9"}]},
        {"userid":"19","username":"external","userdirectoryid":"18","roleid":"1","usrgrps":[{"usrgrpid":"9"}]}]}'
    export FAKE_MEMBERS='{"other":["example"],"external":["elsewhere"]}'
}

@test "setup 同名 LDAP 目錄 bind_dn 相同但主機不同，移除時還原主機與密碼" {
    existing_directory
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==0 and d['initial']==d['state']
assert d['applied']['userdirectory'][0]['host']=='ldaps://192.0.2.10'
assert not find('userdirectory.delete')
assert find('userdirectory.update')[-1]['bind_password']=='bind'
assert 'bind_password' not in d['saved']['before']['userdirectory']['16']"
}

@test "setup 同名 LDAP 目錄 bind_dn 不同時拒絕套用且零寫入" {
    existing_directory
    unset FAKE_ROUNDTRIP
    export LDAP_BIND_USER=another
    run_setup
    [ "$status" -eq 0 ]
    [[ "$output" == *bind_dn* ]]
    q "assert d['exit']==1
assert all(c['method'].endswith(('.get','.login','.version')) for c in calls)"
    [ ! -e "$SETUP_STATE" ]
}

@test "setup 移除時依還原後的 LDAP 目錄重新同步既有帳號的角色與群組" {
    existing_directory
    export FAKE_PROVISION=1 FAKE_MEMBERS='{"other":["example","lab-users","team-a"],"external":["elsewhere"]}'
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==0 and d['initial']==d['state']
user=d['provisioned']['user'][1]
assert user['roleid']!='1' and len(user['usrgrps'])==2 and {'usrgrpid':'9'} not in user['usrgrps']
assert all('17' not in ids for ids in find('user.delete'))
methods=[c['method'] for c in calls[d['remove_start']:]]
assert methods.index('userdirectory.update') < methods.index('user.provision') < methods.index('usergroup.delete')"
}

@test "setup remove 失敗保留原始狀態檔" {
    write_team
    export FAKE_ROUNDTRIP=1 FAKE_FAIL=token.delete SETUP_STATE="$D/custom.json"
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==1 and find('token.delete')"
    [ -s "$SETUP_STATE" ]
}

@test "setup 停用既有 GPU 範本的過時監控項，移除後還原" {
    write_team
    export FAKE_ROUNDTRIP=1
    export FAKE_OBJECTS='{
      "template":[{"templateid":"10","host":"Linux by Prom"},{"templateid":"11","host":"GPU NVIDIA by Prom","macros":[]}],
      "item":[{"itemid":"12","hostid":"11","key_":"gpu.old","status":"0"}]}'
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==0 and d['initial']==d['state']
assert dict(d['initial']['item'][0],status='1') in d['applied']['item']
assert all('12' not in ids for ids in find('item.delete'))"
}

@test "setup 移除後保留管理者新增的主機巨集與秘密巨集" {
    write_team
    export FAKE_ROUNDTRIP=1
    export FAKE_OBJECTS='{"hostgroup":[{"groupid":"12","name":"Other"}],
      "host":[{"hostid":"13","host":"node-1","hostgroups":[{"groupid":"12"}],
        "parentTemplates":[],"macros":[{"macro":"{$NODE_EXPORTER_HOST}","value":"old"}]}]}'
    export FAKE_EDIT='{"host":{"13":{"macros":[{"macro":"{$KEEP}","value":"manual"},
        {"macro":"{$SECRET}","hostmacroid":"81","type":"1","value":"hidden"}]}}}'
    run_setup
    [ "$status" -eq 0 ]
    q "import os
expected=d['initial']
expected['host'][0]['macros'].extend(json.loads(os.environ['FAKE_EDIT'])['host']['13']['macros'])
assert d['exit']==0 and d['state']==expected, d['state']['host']"
}

@test "setup remove 依 key_ 對應同主機重建的同名監控項原型" {
    write_team
    export FAKE_ROUNDTRIP=1
    export FAKE_OBJECTS='{
      "itemprototype":[{"itemid":"21","hostid":"11","name":"Usage","key_":"disk.used"}],
      "dashboard":[{"dashboardid":"1","name":"Global view","pages":[{"widgets":[
        {"type":"graphprototype","fields":[{"type":"5","name":"itemid.0","value":"21"}]}]}]}]}'
    export FAKE_REPLACE='{"itemprototype":[
      {"itemid":"30","hostid":"11","name":"Usage","key_":"disk.free"},
      {"itemid":"31","hostid":"11","name":"Usage","key_":"disk.used"}]}'
    run_setup
    [ "$status" -eq 0 ]
    q "expected=d['initial']['dashboard']
expected[0]['pages'][0]['widgets'][0]['fields'][0]['value']='31'
assert d['exit']==0 and d['state']['dashboard']==expected"
}

@test "setup remove 找不到重建的儀表板引用時移除該欄位、回報失敗並保留狀態檔" {
    write_team
    export FAKE_ROUNDTRIP=1 SETUP_STATE="$D/custom.json"
    export FAKE_OBJECTS='{
      "item":[{"itemid":"21","hostid":"11","key_":"system.uptime"}],
      "dashboard":[{"dashboardid":"1","name":"Global view","pages":[{"widgets":[
        {"type":"item","fields":[{"type":"4","name":"itemid.0","value":"21"},{"type":"0","name":"rf_rate","value":"60"}]}]}]}]}'
    export FAKE_REPLACE='{"item":[{"itemid":"31","hostid":"12","key_":"system.uptime"}]}'
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==1
expected=d['initial']['dashboard']
expected[0]['pages'][0]['widgets'][0]['fields'].pop(0)
assert d['state']['dashboard']==expected and find('host.delete')"
    [[ "$output" == *error* ]]
    [ -s "$SETUP_STATE" ]
}

@test "setup 重跑後移除仍保留兩次套用之間新增的主機巨集" {
    write_team
    export FAKE_ROUNDTRIP=1
    export FAKE_OBJECTS='{"hostgroup":[{"groupid":"12","name":"Nodes/team"}],
      "host":[{"hostid":"13","host":"node-1","hostgroups":[],"parentTemplates":[],"macros":[]}]}'
    export FAKE_EDIT_BETWEEN='{"host":{"13":{"hostgroups":[{"groupid":"12"}],
      "macros":[{"macro":"{$KEEP}","value":"manual"}]}}}'
    run_setup
    [ "$status" -eq 0 ]
    q "import os
calls=calls[:d['remove_start']]
updates=find('host.update',hostid='13')
manual=json.loads(os.environ['FAKE_EDIT_BETWEEN'])['host']['13']['macros'][0]
assert len(updates)==2 and manual in updates[1]['macros']
expected=d['initial']
expected['host'][0]['macros'].append(manual)
assert d['exit']==0 and d['state']==expected, d['state']['host']"
}

@test "setup remove 的 user.provision 失敗時回傳 1 並保留狀態檔" {
    existing_directory
    export FAKE_REMOVE_FAIL=user.provision
    run_setup
    [ "$status" -eq 0 ]
    q "calls=calls[d['remove_start']:]
assert ['17'] in find('user.provision')
assert d['exit']==1, d['exit']"
    [ -s "$SETUP_STATE" ]
}

@test "setup remove 還原後未開啟佈建的目錄不重新佈建，只刪套用後才登入的帳號" {
    existing_directory
    export FAKE_OBJECTS="$(python3 -c "import json,os
d=json.loads(os.environ['FAKE_OBJECTS'])
d['userdirectory'][0]['provision_status']='0'
d['user']=[u for u in d['user'] if u['userid']!='17']
print(json.dumps(d))")"
    export FAKE_JIT=1
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==0, d['exit']
assert not find('user.provision')
assert ['88'] in find('user.delete'), find('user.delete')
assert d['state']==d['initial'], d['state']"
}

@test "setup 既有目錄未開啟佈建但已有帳號時拒絕套用且零寫入" {
    existing_directory
    unset FAKE_ROUNDTRIP
    export FAKE_OBJECTS="${FAKE_OBJECTS/\"provision_status\":\"1\"/\"provision_status\":\"0\"}"
    run_setup
    [ "$status" -eq 0 ]
    [[ "$output" == *provisioning* ]]
    q "assert d['exit']==1
assert all(c['method'].endswith(('.get','.login','.version')) for c in calls)"
    [ ! -e "$SETUP_STATE" ]
}

@test "setup remove 在 LDAP 查不到資料時不同步帳號、回報失敗並保留狀態檔" {
    existing_directory
    export FAKE_LDAP_DOWN=1
    run_setup
    [ "$status" -eq 0 ]
    [[ "$output" == *LDAP* ]]
    q "assert d['exit']==1, d['exit']
assert not [c for c in calls[d['remove_start']:] if c['method']=='user.provision']
assert d['state']['user'][1]==d['initial']['user'][1]"
    [ -s "$SETUP_STATE" ]
}

@test "setup remove 同步途中 LDAP 斷線時回報失敗並保留狀態檔" {
    existing_directory
    export FAKE_LDAP_DROP=1
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==1, d['exit']
assert not [c for c in calls[d['remove_start']:] if c['method']=='usergroup.delete']"
    [ -s "$SETUP_STATE" ]
}

@test "setup remove 同步途中 LDAP 斷線，恢復後重跑會還原帳號" {
    existing_directory
    export FAKE_LDAP_DROP=1 FAKE_RETRY=1
    run_setup
    [ "$status" -eq 0 ]
    [[ "$output" == *"created objects were kept"*usergroup* ]]
    q "assert d['first_exit']!=0 and d['first']['user'][1]['roleid']=='0' and d['first']['token_exists']
assert d['exit']==0 and d['state']==d['initial'], d['state']"
    [ ! -e "$SETUP_STATE" ]
}

removed_mapping() {
    existing_directory
    export FAKE_OBJECTS="$(python3 -c "import json,os,sys
d=json.loads(os.environ['FAKE_OBJECTS'])
d['usergroup']=[{'usrgrpid':'9','name':'Disabled'},{'usrgrpid':'40','name':'Gone'}]
gone={'name':'gone','roleid':'1','user_groups':[{'usrgrpid':'40'}]}
d['userdirectory'][0]['provision_groups']=d['userdirectory'][0]['provision_groups']*int(sys.argv[1])+[gone]
print(json.dumps(d))" "$1")"
    export FAKE_REMOVE_ROWS='{"usergroup":["40"]}'
}

@test "setup remove 略過 LDAP 目錄中使用者群組已刪除的對應" {
    removed_mapping 1
    run_setup
    [ "$status" -eq 0 ]
    [[ "$output" == *"warning: userdirectory 16"*gone* ]]
    q "assert d['exit']==0, d['exit']
assert [g['name'] for g in d['state']['userdirectory'][0]['provision_groups']]==['example']
assert d['state']['role']==d['initial']['role'] and d['state']['host']==d['initial']['host']"
}

@test "setup remove 的 LDAP 對應全部失效時不同步帳號，還原其餘並保留狀態檔" {
    removed_mapping 0
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==1, d['exit']
after=[c['method'] for c in calls[d['remove_start']:]]
assert 'user.provision' not in after
assert after.index('userdirectory.get') < after.index('template.get')"
    [ -s "$SETUP_STATE" ]
}

@test "setup remove 的認證設定還原失敗時還原其餘並保留狀態檔" {
    write_team
    export FAKE_ROUNDTRIP=1 FAKE_REMOVE_ROWS='{"usergroup":["40"]}'
    export FAKE_OBJECTS='{"usergroup":[{"usrgrpid":"9","name":"Disabled"},{"usrgrpid":"40","name":"Gone"}],
      "authentication":{"disabled_usrgrpid":"40"}}'
    run_setup
    [ "$status" -eq 0 ]
    [[ "$output" == *"cannot restore authentication"* ]]
    q "assert d['exit']==1 and d['state']['dashboard'][0]==d['initial']['dashboard'][0]
assert not [c for c in calls[d['remove_start']:] if c['method'].endswith('.delete')]"
    [ -s "$SETUP_STATE" ]
}

@test "setup remove 能登入 LDAP 但查不到任何人的群組時不同步帳號，恢復後重跑會還原" {
    existing_directory
    export FAKE_LDAP_EMPTY=1 FAKE_RETRY=1
    run_setup
    [ "$status" -eq 0 ]
    [[ "$output" == *"no user"*group* ]]
    q "assert d['first_exit']!=0
assert not [c for c in calls[d['remove_start']:d['retry_start']] if c['method']=='user.provision']
assert d['first']['user']==d['initial']['user']
assert d['exit']==0 and d['state']==d['initial'], d['state']"
    [ ! -e "$SETUP_STATE" ]
}

@test "setup 既有目錄不是用群組過濾條件且已有帳號時拒絕套用且零寫入" {
    existing_directory
    unset FAKE_ROUNDTRIP
    export FAKE_OBJECTS="${FAKE_OBJECTS/\"group_filter\":\"(member=%\{user\})\"/\"group_filter\":\"(member=%\{ref\})\"}"
    [[ "$FAKE_OBJECTS" == *%{ref}* ]]
    run_setup
    [ "$status" -eq 0 ]
    [[ "$output" == *"group filter"* ]]
    q "assert d['exit']==1
assert all(c['method'].endswith(('.get','.login','.version')) for c in calls)"
    [ ! -e "$SETUP_STATE" ]
}

@test "setup 既有目錄的群組過濾條件缺少 %{user} 時拒絕套用且不留狀態檔" {
    existing_directory
    unset FAKE_ROUNDTRIP
    export FAKE_OBJECTS="${FAKE_OBJECTS/(member=%\{user\})/(member=*)}"
    [[ "$FAKE_OBJECTS" == *"(member=*)"* ]]
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==1
assert all(c['method'].endswith(('.get','.login','.version')) for c in calls)"
    [ ! -e "$SETUP_STATE" ]
}

empty_directory() {
    existing_directory
    unset FAKE_ROUNDTRIP
    FAKE_OBJECTS="$(python3 -c "
import json, os, sys
d=json.loads(os.environ['FAKE_OBJECTS'])
directory=d['userdirectory'][0]
directory.update(provision_status=sys.argv[1], group_filter=sys.argv[2])
d['user']=[u for u in d['user'] if u['userdirectoryid']!=directory['userdirectoryid']]
print(json.dumps(d))" "$1" "$2")"
}

@test "setup 既有目錄已開啟佈建且無帳號時，群組過濾條件為 (member=*) 仍拒絕套用且零寫入" {
    empty_directory 1 '(member=*)'
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==1
assert all(c['method'].endswith(('.get','.login','.version')) for c in calls)"
    [[ "$output" == *"group filter"* ]]
    [[ "$output" != *"has users"* ]]
    [ ! -e "$SETUP_STATE" ]
}

@test "setup 既有目錄已開啟佈建且無帳號時，過濾條件同時含 %{ref} 或使用群組成員屬性也拒絕套用" {
    local valid
    empty_directory 1 '(|(member=%{user})(member=%{ref}))'
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==1
assert all(c['method'].endswith(('.get','.login','.version')) for c in calls)"
    [ ! -e "$SETUP_STATE" ]
    empty_directory 1 '(member=%{user})'
    valid='"provision_status": "1"'
    [[ "$FAKE_OBJECTS" == *"$valid"* ]]
    FAKE_OBJECTS="${FAKE_OBJECTS/"$valid"/"$valid, \"group_membership\": \"memberOf\""}"
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==1
assert all(c['method'].endswith(('.get','.login','.version')) for c in calls)"
    [ ! -e "$SETUP_STATE" ]
}

@test "setup 自己建立的目錄被改成群組過濾條件不合格時，重跑不拒絕並改回設定" {
    empty_directory 1 '(member=%{ref})'
    echo '{"created":{"userdirectory":["16"]},"before":{},"links":{},"users":{"1":"0"}}' > "$SETUP_STATE"
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==0
assert '%{user}' in find('userdirectory.update')[-1]['group_filter']"
}

@test "setup 既有目錄未開啟佈建且無帳號時，群組過濾條件為空字串仍可套用" {
    empty_directory 0 ''
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==0 and find('userdirectory.update')"
    [ -s "$SETUP_STATE" ]
}

check_inconsistent_lookup() {
    existing_directory
    if [ "${3:-2}" -gt 2 ]; then
        FAKE_OBJECTS="$(python3 -c "
import json, os
d=json.loads(os.environ['FAKE_OBJECTS'])
d['user'].append(dict(d['user'][1],userid='20',username='second'))
print(json.dumps(d))")"
        export FAKE_MEMBERS="${FAKE_MEMBERS/\}/,\"second\":[\"example\"]\}}"
    fi
    run python3 -c "
import importlib.util, sys
spec = importlib.util.spec_from_file_location('fake', '/repo/monitor/test/zabbix-fake.py')
fake = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fake)
api = fake.api
lookups = 0
def query(method, params):
    global lookups
    result = api(method, params)
    if method == 'userdirectory.test':
        lookups += 1
        if lookups == $1:
            return dict(result, ${2:-roleid=0, usrgrps=[]})
    return result
fake.api = query
fake.main()
" /repo/monitor/zabbix/zabbix-setup.py "$D/out.json"
    [ "$status" -eq 0 ]
    q "calls=calls[d['remove_start']:]
assert len(find('userdirectory.test'))==${3:-2}
assert not find('user.provision')
provisioned=lambda state: [u for u in state['user'] if u['userdirectoryid']=='16']
assert provisioned(d['state'])==provisioned(d['applied']) and provisioned(d['state'])
assert d['exit']==1"
    [ -s "$SETUP_STATE" ]
}

@test "setup remove LDAP 預查先查無群組再查到時不同步也不停權" {
    check_inconsistent_lookup 1
}

@test "setup remove LDAP 預查先查到群組再查無時不同步也不停權" {
    check_inconsistent_lookup 2
}

@test "setup remove LDAP 兩次預查都查到群組但角色不同時不同步也不停權" {
    check_inconsistent_lookup 2 "roleid='2'"
}

@test "setup remove LDAP 兩次預查都查到群組但群組不同時不同步也不停權" {
    check_inconsistent_lookup 2 "usrgrps=[{'usrgrpid':'10'}]"
}

@test "setup remove 第一個帳號查詢一致、後面的帳號不一致時，一個都不同步" {
    check_inconsistent_lookup 4 "roleid='2'" 4
}

@test "setup remove 假伺服器依萬用字元比對還原後的 LDAP 群組" {
    existing_directory
    export FAKE_OBJECTS="${FAKE_OBJECTS/\"name\":\"example\"/\"name\":\"ex*le\"}"
    [[ "$FAKE_OBJECTS" == *'"name":"ex*le"'* ]]
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==0 and find('user.provision')==[['17']]
assert d['state']['user']==d['initial']['user']"
}

@test "setup remove 假伺服器在多個 LDAP 群組符合時選最高角色" {
    existing_directory
    export FAKE_OBJECTS="$(python3 -c "import json,os
d=json.loads(os.environ['FAKE_OBJECTS'])
d['role']=[dict(roleid='1',name='Low',type='1'),dict(roleid='3',name='High',type='3')]
groups=d['userdirectory'][0]['provision_groups']
groups.append(dict(groups[0],name='second',roleid='3'))
print(json.dumps(d))")"
    export FAKE_MEMBERS="${FAKE_MEMBERS/\"example\"/\"example\",\"second\"}"
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==0 and find('user.provision')==[['17']]
assert d['state']['user'][1]['roleid']=='3'"
}

@test "setup remove 列出同步後被停權的帳號" {
    existing_directory
    export FAKE_OBJECTS="$(python3 -c "import json,os
d=json.loads(os.environ['FAKE_OBJECTS'])
d['user'].append(dict(d['user'][1],userid='20',username='active'))
print(json.dumps(d))")"
    export FAKE_MEMBERS='{"active":["example"],"external":["elsewhere"]}'
    run_setup
    [ "$status" -eq 0 ]
    [[ "$output" == *"warning: users without an LDAP group"*17* ]]
    q "assert d['exit']==0 and d['state']['user'][1]['roleid']=='0'"
}

@test "setup remove 略過原值引用的已刪除主機群組、使用者與主機" {
    write_team
    export FAKE_ROUNDTRIP=1
    export FAKE_OBJECTS='{
      "hostgroup":[{"groupid":"11","name":"Gone"},{"groupid":"12","name":"Kept"}],
      "user":[{"userid":"1","username":"Admin","userdirectoryid":"0"},{"userid":"17","username":"gone","userdirectoryid":"0"}],
      "host":[{"hostid":"13","host":"node-1","hostgroups":[{"groupid":"11"},{"groupid":"12"}],"parentTemplates":[],"macros":[]}],
      "dashboard":[{"dashboardid":"1","name":"Global view","users":[{"userid":"17","permission":"2"}],"pages":[{"widgets":[
        {"type":"problems","fields":[{"type":"2","name":"groupids.0","value":"11"},{"type":"2","name":"groupids.1","value":"12"},
          {"type":"3","name":"hostids.0","value":"13"}]}]}]}]}'
    export FAKE_REPLACE='{"user":[{"userid":"1","username":"Admin","userdirectoryid":"0","medias":[]}]}' FAKE_REMOVE_ROWS='{"hostgroup":["11"]}'
    run_setup
    [ "$status" -eq 0 ]
    [[ "$output" == *"warning: dashboard 1"*"warning: host 13"* ]]
    q "assert d['exit']==0, d['exit']
board=d['state']['dashboard'][0]
assert board['users']==[] and [f['value'] for f in board['pages'][0]['widgets'][0]['fields']]==['12','13'], board
assert d['state']['host'][0]['hostgroups']==[{'groupid':'12'}]
assert d['state']['hostgroup']==[{'groupid':'12','name':'Kept'}]"
}

@test "setup remove 保留儀表板引用的網頁監控項" {
    write_team
    export FAKE_ROUNDTRIP=1
    export FAKE_OBJECTS='{"item":[{"itemid":"21","hostid":"99","key_":"web.test.fail[site]","type":"9"}],
      "dashboard":[{"dashboardid":"1","name":"Global view","pages":[{"widgets":[
        {"type":"item","fields":[{"type":"4","name":"itemid.0","value":"21"}]}]}]}]}'
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==0 and d['state']==d['initial'], d['state']['dashboard']"
}

@test "setup 存下權杖摘要失敗時不留下權杖檔" {
    write_team
    export FAKE_ROUNDTRIP=1 FAKE_SAVE_FAIL=token.generate
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['apply_exit']!=0 and d['exit']==0
assert d['state']==d['initial'], d['state']['token_exists']"
}

@test "setup remove 只重新佈建還原目錄的原有與首次登入帳號" {
    existing_directory
    export FAKE_JIT=1
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==0
calls=calls[d['remove_start']:]
assert find('user.provision')==[['17'], ['88']], find('user.provision')
assert any(u['userid']=='88' for u in d['state']['user'])"
}

@test "access: team+other 把主機加入 Nodes/team 和 Nodes/other" {
    write_team
    echo 'other grp-b -' >> "$ACCESS_FILE"
    sed -i 's/access: team/access: team+other/' "$NODES_FILE"
    run_setup
    [ "$status" -eq 0 ]
    q "assert d['exit']==0, d['exit']
g=d['groups']
h=find('host.create', host='big-1')[0]
assert sorted(x['groupid'] for x in h['groups'])==sorted([g['Nodes/team'], g['Nodes/other']]), h['groups']"
}

@test "access 標籤含空名稱或 + 前後有空白時停止建立主機" {
    write_team
    echo 'other grp-b -' >> "$ACCESS_FILE"
    cp "$NODES_FILE" "$NODES_FILE.orig"
    for label in team++other +team team+ 'team +other' 'team + other'; do
        sed "s/access: team/access: $label/" "$NODES_FILE.orig" > "$NODES_FILE"
        run_setup
        q "assert d['exit']==1, d['exit']
assert not find('host.create')"
    done
}

@test "Node extras by Prom 每 1 分鐘用 simple check 檢查 Node exporter TCP" {
    write_team
    export FAKE_HOST_DOWN=0
    run_setup
    [ "$status" -eq 0 ]
    q 'items=find("item.create", hostid="11", key_="net.tcp.service[tcp,{$NODE_EXPORTER_HOST},{$NODE_EXPORTER_PORT}]")
assert len(items)==1, items
item=items[0]
assert item["name"]=="Node exporter TCP" and int(item["type"])==3 and item["delay"]=="1m", item'
}

@test "Node extras by Prom 預設 NODE_EXPORTER_PORT 為 9100" {
    write_team
    export FAKE_HOST_DOWN=0
    run_setup
    [ "$status" -eq 0 ]
    q 'macros=[m for t in find("template.update", templateid="11") for m in t.get("macros", [])]
macros+=find("usermacro.create", hostid="11")
assert [m["value"] for m in macros if m["macro"]=="{$NODE_EXPORTER_PORT}"]==["9100"], macros'
}

check_host_down_trigger() {
    q "triggers=$1
assert len(triggers)==1, triggers
t=triggers[0]
assert t['tags']==[{'tag':'lab-mail','value':'host-down'}], t
assert t['description']=='Host down: no response for 3 checks' and int(t['priority'])==4, t
assert t['expression']=='count(/Node extras by Prom/net.tcp.service[tcp,{\$NODE_EXPORTER_HOST},{\$NODE_EXPORTER_PORT}],#3,\"eq\",0)=3', t"
}

@test "Node extras by Prom 連續 3 次無回應建立 High 的 Host down trigger" {
    write_team
    run_setup
    [ "$status" -eq 0 ]
    check_host_down_trigger "find('trigger.create', description='Host down: no response for 3 checks')"
}

@test "Host down 只在最近 3 筆檢查都失敗時觸發" {
    write_team
    run_setup
    [ "$status" -eq 0 ]
    q 'import re
triggers = find("trigger.create") + find("trigger.update")
expr, = [t["expression"] for t in triggers if t["description"] == "Host down: no response for 3 checks"]
match = re.fullmatch(r"count\(.+,#(\d+),\"eq\",(\d+)\)=(\d+)", expr)
assert match, expr
size, value, threshold = map(int, match.groups())
def fired(history):
    return history[-size:].count(value) == threshold
assert not fired([0]) and not fired([0, 0])
assert fired([0, 0, 0]) and fired([1, 0, 0, 0])
assert not fired([0, 1, 0])'
}

@test "重跑沿用範本自訂 port 並更新原本的 TCP item 和 Host down trigger" {
    write_team
    export FAKE_HOST_DOWN=1
    run_setup
    [ "$status" -eq 0 ]
    q 'for t in find("template.update", templateid="11"):
    if "macros" in t:
        assert any(m["macro"]=="{$NODE_EXPORTER_PORT}" and m["value"]=="9200" for m in t["macros"]), t
assert not find("usermacro.create", hostid="11", macro="{$NODE_EXPORTER_PORT}")
assert not find("usermacro.update", hostmacroid="81") and not find("usermacro.delete")
assert not find("item.delete") and not find("item.create", hostid="11", name="Node exporter TCP")
assert len(find("item.update", itemid="82", name="Node exporter TCP", delay="1m"))==1
assert not any(t["description"].startswith("Host down:") for t in find("trigger.create"))'
    check_host_down_trigger "find('trigger.update', triggerid='83')"
}

@test "setup remove 還原舊 TCP item、下線 trigger 與標籤" {
    write_team
    export FAKE_ROUNDTRIP=1 FAKE_HOST_DOWN=1
    run_setup
    [ "$status" -eq 0 ]
    q 'assert d["exit"]==0 and d["initial"]==d["state"]
assert d["applied"]["trigger"][0]["tags"]==[{"tag":"lab-mail","value":"host-down"}]'
}

@test "setup 預設的狀態檔放在 state 掛載，沒有掛載就停止且零寫入" {
    write_team
    unset SETUP_STATE
    run_setup
    q "assert d['exit']!=0
assert all(c['method'].endswith(('.get','.login','.version')) for c in calls), calls"
    [[ "$output" == *"/run/zabbix/state/setup.json"* ]]
    [ ! -e "$SECRETS_DIR/state" ]
}

@test "磁碟快滿的 trigger 加寄信標籤，降到門檻以下 5% 滿 15 分鐘才恢復" {
    write_team
    run_setup
    [ "$status" -eq 0 ]
    q 'found=find("triggerprototype.update", triggerid="90")
assert len(found)==1, found
t=found[0]
assert t["tags"]==[{"tag":"scope","value":"capacity"},{"tag":"lab-mail","value":"disk-full"}], t
assert t["recovery_mode"]=="1", t
assert t["recovery_expression"]==("max(/Linux by Prom/vfs.fs.pused[node_exporter,\"{#FSNAME}\"],15m)"
    "<{$VFS.FS.PUSED.MAX.CRIT:\"{#FSNAME}\"}-5"), t
assert set(t)=={"triggerid","tags","recovery_mode","recovery_expression"}, t'
}

@test "磁碟寄信門檻把範本 macro 從 90 改成 80，只改這個 macro" {
    write_team
    run_setup
    [ "$status" -eq 0 ]
    q 'found=find("usermacro.update", hostmacroid="85")
assert found==[{"hostmacroid":"85","value":"80"}], found
assert not find("usermacro.create", macro="{$VFS.FS.PUSED.MAX.CRIT}")'
}

@test "範本沒有磁碟門檻 macro 時建立成 80" {
    write_team
    export FAKE_DISK_MACRO=
    run_setup
    [ "$status" -eq 0 ]
    q 'found=find("usermacro.create", macro="{$VFS.FS.PUSED.MAX.CRIT}")
assert found==[{"hostid":"10","macro":"{$VFS.FS.PUSED.MAX.CRIT}","value":"80"}], found'
}

@test "磁碟門檻已經是 80 時重跑不再寫入" {
    write_team
    export FAKE_DISK_MACRO=80
    run_setup
    [ "$status" -eq 0 ]
    q 'assert not find("usermacro.update", hostmacroid="85")
assert not find("usermacro.create", macro="{$VFS.FS.PUSED.MAX.CRIT}")'
}

@test "範本沒有磁碟 trigger 時警告，其他設定照做" {
    write_team
    export FAKE_NO_DISK=1
    run_setup
    [ "$status" -eq 0 ]
    [[ "$output" == *"warning: "*"Space is critically low"* ]]
    q 'assert d["exit"]==0 and not find("triggerprototype.update"), d["exit"]'
}

@test "setup remove 把磁碟 trigger prototype 的標籤與恢復條件改回套用前" {
    write_team
    export FAKE_ROUNDTRIP=1
    run_setup
    [ "$status" -eq 0 ]
    q 'assert d["exit"]==0, d["exit"]
applied=d["applied"]["triggerprototype"][0]
assert {"tag":"lab-mail","value":"disk-full"} in applied["tags"] and applied["recovery_mode"]=="1", applied
first, last = d["initial"]["triggerprototype"][0], d["state"]["triggerprototype"][0]
for field in ("tags", "recovery_mode", "recovery_expression"):
    assert last[field]==first[field], (field, last[field], first[field])'
}

@test "setup remove 把磁碟寄信門檻 macro 還原成原值" {
    write_team
    export FAKE_ROUNDTRIP=1
    run_setup
    [ "$status" -eq 0 ]
    q 'assert d["exit"]==0 and d["initial"]==d["state"], d["state"]["usermacro"]
assert [m["value"] for m in d["applied"]["usermacro"] if m["hostmacroid"]=="85"]==["80"], d["applied"]["usermacro"]'
}

@test "setup remove 刪掉自己建立的磁碟寄信門檻 macro" {
    write_team
    export FAKE_ROUNDTRIP=1 FAKE_DISK_MACRO=
    run_setup
    [ "$status" -eq 0 ]
    q 'assert d["exit"]==0 and d["initial"]==d["state"], d["state"]["usermacro"]
assert any(m["macro"]=="{$VFS.FS.PUSED.MAX.CRIT}" and m["value"]=="80" for m in d["applied"]["usermacro"]), d["applied"]["usermacro"]'
}
