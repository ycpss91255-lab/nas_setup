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
    run python3 /repo/monitor/test/zabbix-fake.py /repo/monitor/zabbix/zabbix-setup.py "$D/out.json"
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
    run_setup
    [ "$status" -eq 0 ]
    q 'items=find("item.create", hostid="11", key_="net.tcp.service[tcp,{$NODE_EXPORTER_HOST},{$NODE_EXPORTER_PORT}]")
assert len(items)==1, items
item=items[0]
assert item["name"]=="Node exporter TCP" and int(item["type"])==3 and item["delay"]=="1m", item'
}

@test "Node extras by Prom 預設 NODE_EXPORTER_PORT 為 9100" {
    write_team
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

@test "總覽元件高度依全部群組的主機台數,群組儀表板依自己的台數" {
    write_team
    export FAKE_GROUP_HOSTS='{"Nodes/lab": 15, "Nodes/team": 2}'
    run_setup
    q "top=find('dashboard.update', dashboardid='1')[0]['pages'][0]['widgets'][0]
assert top['height']=='9', top['height']
team=find('dashboard.create', name='Nodes: team')[0]['pages'][0]['widgets'][0]
assert team['height']=='3', team['height']"
}

@test "主機超過元件的顯示列數時,高度只算到顯示列數" {
    write_team
    export FAKE_GROUP_HOSTS='{"Nodes/lab": 150}'
    run_setup
    q "top=find('dashboard.update', dashboardid='1')[0]['pages'][0]['widgets'][0]
assert fields(top, 'show_lines')==['100'], top['fields']
assert top['height']=='46', top['height']"
}
