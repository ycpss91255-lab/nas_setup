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

gpu_templates() {
    export FAKE_GPU_TEMPLATES='{"GPU NVIDIA by Prom": "201", "GPU Jetson by Prom": "202", "GPU NVIDIA unified memory by Prom": "203"}'
}

write_gpu_node() {
    printf 'admins lab-admins super\nteam team-a .*\n' > "$ACCESS_FILE"
    printf -- "- targets: ['192.0.2.22:9100']\n  labels: {host: big-1%s}\n" "$1" > "$NODES_FILE"
}

existing_gpu_host() {
    export FAKE_HOSTS="[{\"hostid\": \"501\", \"host\": \"big-1\", \"hostgroups\": [], \"macros\": [], \"parentTemplates\": [{\"templateid\": \"10\"}, {\"templateid\": \"11\"}, {\"templateid\": \"$1\"}]}]"
}

items_of="def items(t):
    return {p['key_']: p for p in find('item.create', hostid=t)}"

@test "共享記憶體 NVIDIA 機型的 GPU 記憶體用系統記憶體算,其他數值照舊抓 exporter" {
    gpu_templates
    write_gpu_node ', gpu: nvidia-unified'
    run_setup
    [ "$status" -eq 0 ]
    q "$items_of
u=items('203'); n=items('201')
total='last(//vm.memory.total[node_exporter])'
assert u['gpu.memory.total']['type']=='15' and u['gpu.memory.total']['params']==total, u['gpu.memory.total']
assert u['gpu.memory.used']['type']=='15' and u['gpu.memory.used']['params']==total+'-last(//vm.memory.available[node_exporter])', u['gpu.memory.used']
for k in ('gpu.memory.total','gpu.memory.used'):
    assert u[k]['value_type']==n[k]['value_type'] and u[k]['units']=='B' and u[k]['delay']=='1m', u[k]
    assert n[k]['type']=='18' and 'nvidia_smi_memory' in n[k]['preprocessing'][0]['params'], n[k]
for k in ('gpu.utilization','gpu.temperature','gpu.power'):
    assert u[k]['preprocessing']==n[k]['preprocessing'], k
h=find('host.create', host='big-1')[0]
assert {'templateid':'203'} in h['templates'] and {'templateid':'201'} not in h['templates'], h
assert not [m for m in h['macros'] if m['macro']=='{\$GPU_EXPORTER_PORT}'], h"
}

@test "共享記憶體機型標明 shared,獨立顯卡標 dedicated,群組儀表板用文字欄顯示" {
    gpu_templates
    printf 'admins lab-admins super\nteam team-a .* dashboard\n' > "$ACCESS_FILE"
    printf -- "- targets: ['192.0.2.22:9100']\n  labels: {host: big-1, gpu: nvidia-unified}\n" > "$NODES_FILE"
    run_setup
    [ "$status" -eq 0 ]
    q "$items_of
for t,kind in (('201','dedicated'),('202','shared'),('203','shared')):
    i=items(t)['gpu.memory.type']
    assert i['name']=='GPU memory type' and i['value_type']=='1', i
    assert i['preprocessing'][0]['params']=='return \\'%s\\';' % kind, i
assert not items('201')['gpu.memory.used'].get('description'), items('201')['gpu.memory.used']
top=find('dashboard.create', name='Nodes: team')[0]['pages'][0]['widgets'][0]
f={x['name']:x['value'] for x in top['fields']}
n=[k.split('.')[1] for k,v in f.items() if k.endswith('.item') and v=='GPU memory type']
assert len(n)==1, f
assert f.get('columns.%s.display_value_as' % n[0])=='1', f
assert [k for k in f if k.endswith('.display_value_as')]==['columns.%s.display_value_as' % n[0]], f"
}

@test "既有主機改成共享記憶體機型時不清除舊 GPU 範本的 item 與歷史" {
    gpu_templates
    write_gpu_node ', gpu: nvidia-unified'
    existing_gpu_host 201
    run_setup
    [ "$status" -eq 0 ]
    q "u=find('host.update', hostid='501')[0]
assert {'templateid':'203'} in u['templates'] and {'templateid':'201'} not in u['templates'], u
assert 'templates_clear' not in u, u"
}

@test "拿掉 gpu 標籤仍清除 GPU 範本" {
    gpu_templates
    write_gpu_node ''
    existing_gpu_host 203
    run_setup
    [ "$status" -eq 0 ]
    q "u=find('host.update', hostid='501')[0]
assert u['templates_clear']==[{'templateid':'203'}], u"
}
