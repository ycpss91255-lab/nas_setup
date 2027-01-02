#!/usr/bin/env bats

setup() {
    D="$(mktemp -d)"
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

@test "alert 和 provision 未套用就 remove 不呼叫 API，provision 說明由 setup remove 重新同步角色與群組" {
    run_remove alert
    q "assert not d['calls']"
    run_remove provision
    q "assert not d['calls']"
    [[ "$output" == *"setup remove"* && "$output" == *user.get* && "$output" == *user.provision* ]]
    [[ "$output" == *role* && "$output" == *group* ]]
}

@test "alert 重跑後還原既有動作、媒體、空群組及未連 agent 的主機" {
    export FAKE_ROUNDTRIP=1
    printf 'SYSLOG_HOST=192.0.2.1\nNAS_ADDRESS=192.0.2.2\n' > "$ALERT_CONFIG"
    export FAKE_OBJECTS='{
      "hostgroup":[{"groupid":"5","name":"Services"}],
      "host":[{"hostid":"6","host":"Zabbix server","parentTemplates":[]}],
      "template":[{"templateid":"7","host":"Zabbix server health"},{"templateid":"8","host":"Linux by Zabbix agent"}],
      "action":[{"actionid":"9","name":"Lab syslog: DNS, agent, uplink","eventsource":"0","status":"1","esc_period":"2h",
        "pause_symptoms":"0","pause_suppressed":"0","filter":{"evaltype":"0","conditions":[{"conditiontype":"4","operator":"5","value":"3"},
        {"conditiontype":"16","operator":"11"},
        {"conditiontype":"26","operator":"0","value":"host-down","value2":"lab-mail"}]},"operations":[{"operationtype":"0","evaltype":"0","esc_period":"0","esc_step_from":"1","esc_step_to":"1","opmessage_grp":[],"opmessage_usr":[],"opconditions":[{"conditiontype":"14","operator":"0","value":"0"}],"opmessage":{"default_msg":"1","mediatypeid":"10"}},
        {"operationtype":"0","evaltype":"0","esc_period":"0","esc_step_from":"1","esc_step_to":"1","opmessage_grp":[],"opmessage_usr":[],"opconditions":[],"opmessage":{"default_msg":"0","subject":"s","message":"m","mediatypeid":"10"}}],
        "recovery_operations":[{"operationtype":"11","opmessage":{"default_msg":"1"}}]}],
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

@test "alert 舊版已套用仍警告並建立基準，移除後還原" {
    export FAKE_ROUNDTRIP=1
    export FAKE_OBJECTS='{"action":[{"actionid":"9","name":"Lab syslog: DNS, agent, uplink","eventsource":"0","status":"1",
      "esc_period":"2h","pause_symptoms":"0","pause_suppressed":"0","operations":[],"recovery_operations":[],
      "filter":{"evaltype":"0","conditions":[{"conditiontype":"3","operator":"2","value":"Lab uplink down"}]}}]}'
    printf 'SYSLOG_HOST=192.0.2.1\n' > "$ALERT_CONFIG"
    run_script alert syslog
    [[ "$output" == *"warning: previous installation without"* ]]
    q "assert d['saved'] and d['initial']!=d['applied'] and d['initial']==d['state']"
}

@test "alert 缺少狀態目錄時失敗且零寫入" {
    export ALERT_STATE="$D/missing/state.json"
    printf 'SYSLOG_HOST=192.0.2.1\n' > "$ALERT_CONFIG"
    run_script alert syslog
    q "assert all(c['method'].endswith(('.get','.login','.version')) for c in d['calls'])" 1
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

@test "alert 建立主機後存檔失敗立即刪除主機，保留先前紀錄供移除" {
    export FAKE_ROUNDTRIP=1 FAKE_SAVE_FAIL=host.create
    printf 'NAS_ADDRESS=192.0.2.2\n' > "$ALERT_CONFIG"
    run_script alert nas
    q "assert d['apply_exit']!=0 and d['initial']==d['state']
assert d['saved']['created']['hostgroup']==[d['applied']['hostgroup'][0]['groupid']]
assert not d['applied']['host']
writes=[c for c in d['calls'][:d['remove_start']] if not c['method'].endswith(('.get','.login','.version'))]
assert [c['method'] for c in writes]==['hostgroup.create','host.create','host.delete']
assert len(writes[-1]['params'])==1 and find('hostgroup.delete')"
}

@test "alert 停用既有過時監控項、觸發條件、舊郵件動作與媒體，移除後還原" {
    export FAKE_ROUNDTRIP=1
    printf 'NAS_ADDRESS=192.0.2.2\nSYSLOG_HOST=192.0.2.1\n' > "$ALERT_CONFIG"
    export FAKE_OBJECTS='{
      "hostgroup":[{"groupid":"5","name":"Services"}],
      "host":[{"hostid":"6","host":"NAS","description":"old","hostgroups":[{"groupid":"5"}],"parentTemplates":[],
        "tags":[{"tag":"managed-by","value":"zabbix-alert"}],"macros":[{"macro":"{$NAS_ADDRESS}","hostmacroid":"11","value":"192.0.2.3"}]}],
      "item":[{"itemid":"7","hostid":"6","key_":"old.ping","status":"0"}],
      "trigger":[{"triggerid":"8","hostid":"6","description":"Old ping","status":"0"}],
      "action":[{"actionid":"9","name":"Lab mail: Average and above","status":"0","filter":{"evaltype":"0","conditions":[]}}],
      "mediatype":[{"mediatypeid":"10","name":"Lab mail","status":"0"}]}'
    run_script alert nas syslog
    q "for obj in ('item','trigger','action','mediatype'):
    old=d['initial'][obj][0]
    assert dict(old,status='1') in d['applied'][obj], obj
    assert all(old[obj+'id'] not in ids for ids in find(obj+'.delete')), obj
assert d['initial']==d['state'], d['state']"
}

@test "alert 移除後保留管理者新增的 Admin 通知媒體" {
    export FAKE_ROUNDTRIP=1
    printf 'SYSLOG_HOST=192.0.2.1\n' > "$ALERT_CONFIG"
    export FAKE_OBJECTS='{"mediatype":[{"mediatypeid":"7","name":"Email","status":"0"}],
      "user":[{"username":"Admin","userid":"1","userdirectoryid":"0","medias":[
        {"mediatypeid":"7","sendto":"first-admin","active":"0","severity":"63","period":"1-7,00:00-24:00"}]}]}'
    export FAKE_EDIT='{"user":{"1":{"medias":[
      {"mediatypeid":"7","sendto":"second-admin","active":"0","severity":"63","period":"1-7,00:00-24:00"}]}}}'
    run_script alert syslog
    q "import os
expected=d['initial']
expected['user'][0]['medias'].extend(json.loads(os.environ['FAKE_EDIT'])['user']['1']['medias'])
assert d['state']==expected, d['state']['user']"
}

@test "alert 重跑後移除仍保留兩次套用之間新增的 Admin 通知媒體" {
    export FAKE_ROUNDTRIP=1
    printf 'SYSLOG_HOST=192.0.2.1\n' > "$ALERT_CONFIG"
    export FAKE_OBJECTS='{"mediatype":[{"mediatypeid":"7","name":"Email","status":"0"}]}'
    export FAKE_EDIT_BETWEEN='{"user":{"1":{"medias":[
      {"mediatypeid":"7","sendto":"second-admin","active":"0","severity":"63","period":"1-7,00:00-24:00"}]}}}'
    run_script alert syslog
    q "import os
manual=json.loads(os.environ['FAKE_EDIT_BETWEEN'])['user']['1']['medias'][0]
updates=[c['params'] for c in d['calls'][:d['remove_start']] if c['method']=='user.update']
assert len(updates)==2 and manual in updates[1]['medias']
expected=d['initial']
expected['user'][0]['medias'].append(manual)
assert d['state']==expected, d['state']['user']"
}

@test "alert remove 還原並存的兩個 syslog action" {
    export FAKE_ROUNDTRIP=1
    printf 'SYSLOG_HOST=192.0.2.1\n' > "$ALERT_CONFIG"
    export FAKE_OBJECTS='{"action":[
      {"actionid":"9","name":"Lab syslog: DNS, agent, uplink","status":"0","filter":{"evaltype":"0","conditions":[]}},
      {"actionid":"10","name":"Lab syslog: DNS, agent, uplink, certificates","status":"1","eventsource":"0",
       "esc_period":"2h","pause_symptoms":"0","pause_suppressed":"0","filter":{"evaltype":"0","conditions":[]},
       "operations":[],"recovery_operations":[]}]}'
    run_script alert syslog
    q "assert [a['status'] for a in d['applied']['action']]==['1','0']
assert d['state']==d['initial']"
}

@test "alert remove 還原憑證主機、巨集與舊 DNS trigger，移除新增的相依項目" {
    export FAKE_ROUNDTRIP=1
    cat > "$ALERT_CONFIG" <<'ENV'
CERT_HOST=nas.example.test
CERT_CA_FILE=/etc/ssl/certs/ca-certificates.crt
LAB_DNS_SERVER=192.0.2.1
LAB_DNS_NAME=nas.example.test
LAB_DNS_EXPECT=192.0.2.2
ENV
    export FAKE_OBJECTS='{"host":[
      {"hostid":"6","host":"Lab certificates","description":"old","hostgroups":[],"parentTemplates":[],"interfaces":[],
       "tags":[{"tag":"managed-by","value":"zabbix-alert"}],"macros":[{"hostmacroid":"9","macro":"{$CA_NOT_AFTER}","value":"1"}]},
      {"hostid":"7","host":"Lab DNS","description":"old","hostgroups":[],"parentTemplates":[],"interfaces":[],
       "tags":[{"tag":"managed-by","value":"zabbix-alert"}],"macros":[]}],
      "trigger":[{"triggerid":"8","hostid":"7","description":"Lab DNS: no answer over UDP","status":"0"}]}'
    run_script alert cert dns
    q "a=d['applied']
assert a['trigger'][0]['status']=='1'
assert any(t['description']=='Lab DNS: no answer' and t['dependencies'] for t in a['trigger'])
master,=[i['itemid'] for i in a['item'] if i['key_'].startswith('web.certificate.get')]
assert len([i for i in a['item'] if i.get('master_itemid')==master])==2
assert a['host'][0]['macros'][0]['value']!='1'
assert d['initial']==d['state'], d['state']"
}

@test "alert 舊環境縮減再加回 NAS 埠會重新啟用 item 與 trigger" {
    export FAKE_ROUNDTRIP=1
    printf 'NAS_ADDRESS=192.0.2.2\nNAS_TCP_PORTS=443,445\n' > "$ALERT_CONFIG"
    export FAKE_INTERIM_CONFIG=$'NAS_ADDRESS=192.0.2.2\nNAS_TCP_PORTS=443'
    run_script alert nas
    q "for obj,field in [('item','name'),('trigger','description')]:
    old,=[r for r in d['initial'][obj] if '445' in r[field]]
    assert dict(old,status='1') in d['interim'][obj]
    assert old['status']=='0' and old in d['applied'][obj]
    assert all('status' not in p for p in find(obj+'.update') if p[obj+'id']!=old[obj+'id'])
assert d['state']==d['initial']"
}

@test "alert 舊環境改回憑證位址會重新啟用原 master item" {
    export FAKE_ROUNDTRIP=1
    printf 'CERT_HOST=nas.example.test\nCERT_CA_FILE=/etc/ssl/certs/ca-certificates.crt\nCERT_ADDRESS=192.0.2.1\n' > "$ALERT_CONFIG"
    export FAKE_INTERIM_CONFIG="$(sed 's/192.0.2.1/192.0.2.2/' "$ALERT_CONFIG")"
    run_script alert cert
    q "master,=[i for i in d['initial']['item'] if i['key_'].startswith('web.certificate.get')]
assert dict(master,status='1') in d['interim']['item']
assert master['status']=='0' and master in d['applied']['item']
assert d['state']==d['initial']"
}

@test "alert 舊環境改回第一個憑證埠會保留原 CA 到期 trigger" {
    export FAKE_ROUNDTRIP=1
    printf 'CERT_HOST=nas.example.test\nCERT_CA_FILE=/etc/ssl/certs/ca-certificates.crt\nCERT_PORTS=636,443\n' > "$ALERT_CONFIG"
    export FAKE_INTERIM_CONFIG="$(sed 's/636,443/8443,443/' "$ALERT_CONFIG")"
    run_script alert cert
    q "def ca(stage):
    row,=[t for t in d[stage]['trigger'] if 'CA expires' in t['description']]
    return row
assert 'cert.not_after[8443]' in ca('interim')['expression']
assert ca('applied')==ca('initial')
assert d['state']==d['initial']"
}

@test "alert remove 警告已刪除的既有 trigger 並完成其餘還原" {
    export FAKE_ROUNDTRIP=1 FAKE_REPLACE='{"trigger":[]}'
    export FAKE_OBJECTS='{"host":[{"hostid":"6","host":"NAS","description":"old","hostgroups":[],"parentTemplates":[],
      "tags":[{"tag":"managed-by","value":"zabbix-alert"}],"macros":[]}],
      "trigger":[{"triggerid":"8","hostid":"6","description":"Old ping"}]}'
    printf 'NAS_ADDRESS=192.0.2.2\n' > "$ALERT_CONFIG"
    run_script alert nas
    [[ "$output" == *"warning: trigger 8 missing"*"backup"* ]]
    q "assert d['state']==dict(d['initial'],trigger=[])"
    [ ! -e "$ALERT_STATE" ]
}

@test "alert remove 保留管理者新增的主機介面" {
    export FAKE_ROUNDTRIP=1
    printf 'LAB_DNS_SERVER=192.0.2.1\nLAB_DNS_NAME=nas.example.test\nLAB_DNS_EXPECT=192.0.2.2\n' > "$ALERT_CONFIG"
    export FAKE_OBJECTS='{"host":[{"hostid":"7","host":"Lab DNS","description":"old","hostgroups":[],"parentTemplates":[],"interfaces":[],
       "tags":[{"tag":"managed-by","value":"zabbix-alert"}],"macros":[]}]}'
    export FAKE_EDIT='{"host":{"7":{"interfaces":[{"interfaceid":"90","type":"2","main":"1","useip":"1","ip":"192.0.2.9","dns":"",
      "port":"161","details":{"version":"2","community":"public"}}]}}}'
    run_script alert dns
    q "import os
assert len(d['applied']['host'][0]['interfaces'])==1
expected=d['initial']
expected['host'][0]['interfaces'].extend(json.loads(os.environ['FAKE_EDIT'])['host']['7']['interfaces'])
assert d['state']==expected, d['state']['host']"
}

@test "alert remove 略過已刪除的媒體類型並完成其餘還原" {
    export FAKE_ROUNDTRIP=1
    printf 'SYSLOG_HOST=192.0.2.1\n' > "$ALERT_CONFIG"
    export FAKE_OBJECTS='{"mediatype":[{"mediatypeid":"7","name":"Email","status":"0"}],
      "user":[{"username":"Admin","userid":"1","userdirectoryid":"0","medias":[
        {"mediatypeid":"7","sendto":"first-admin","active":"0","severity":"63","period":"1-7,00:00-24:00"}]}]}'
    export FAKE_REMOVE_ROWS='{"mediatype":["7"]}'
    run_script alert syslog
    [[ "$output" == *"warning: user 1"*mediatype* ]]
    q "assert d['state']['user'][0]['medias']==[] and d['state']['mediatype']==[] and d['state']['action']==[]"
    [ ! -e "$ALERT_STATE" ]
}

@test "alert remove 有物件還原失敗時繼續其餘還原並保留狀態檔" {
    export FAKE_ROUNDTRIP=1 FAKE_REMOVE_FAIL=action.update
    printf 'SYSLOG_HOST=192.0.2.1\n' > "$ALERT_CONFIG"
    export FAKE_OBJECTS='{"action":[{"actionid":"9","name":"Lab mail: Average and above","status":"0","filter":{"evaltype":"0","conditions":[]}}],
      "mediatype":[{"mediatypeid":"10","name":"Lab mail","status":"0"}]}'
    run_script alert syslog
    [[ "$output" == *"error: cannot restore action 9"* ]]
    q "assert d['initial']['mediatype'][0] in d['state']['mediatype'] and d['state']['action'][0]['status']=='1'
assert not [c for c in d['calls'][d['remove_start']:] if c['method'].endswith('.delete')]" 1
    [ -s "$ALERT_STATE" ]
}

@test "alert 狀態檔損壞時說明原因且零寫入" {
    printf '{' > "$ALERT_STATE"
    run_script alert remove
    [[ "$output" == *"error: cannot read $ALERT_STATE"* && "$output" != *Traceback* ]]
    q "assert not d['calls']" 1
    [ -s "$ALERT_STATE" ]
}

@test "alert remove 觸發條件還原失敗時不刪除新物件，重跑後完整還原" {
    export FAKE_ROUNDTRIP=1 FAKE_REMOVE_FAIL=trigger.update FAKE_RETRY=1 FAKE_KEEP_INTERIM=1
    printf 'CERT_HOST=nas.example.test\nCERT_CA_FILE=/etc/ssl/certs/ca-certificates.crt\nCERT_PORTS=636,443\n' > "$ALERT_CONFIG"
    export FAKE_INTERIM_CONFIG="$(sed 's/636,443/8443,443/' "$ALERT_CONFIG")"
    run_script alert cert
    q "first=d['calls'][d['remove_start']:d['retry_start']]
assert d['first_exit']!=0
assert not [c['method'] for c in first if c['method'].endswith('.delete')], first
ids=lambda stage, obj: {r[obj+'id'] for r in d[stage][obj]}
assert all(ids('initial',o) <= ids('first',o) for o in ('trigger','item'))
assert d['state']==d['initial'], d['state']"
    [ ! -e "$ALERT_STATE" ]
}

@test "alert remove 略過已刪除的伺服器範本並完成其餘還原" {
    export FAKE_ROUNDTRIP=1 FAKE_REMOVE_ROWS='{"template":["8"]}'
    printf 'SYSLOG_HOST=192.0.2.1\n' > "$ALERT_CONFIG"
    export FAKE_OBJECTS='{"host":[{"hostid":"6","host":"Zabbix server","hostgroups":[],"parentTemplates":[{"templateid":"7"},{"templateid":"8"}]}],
      "template":[{"templateid":"7","host":"Zabbix server health"},{"templateid":"8","host":"Linux by Zabbix agent"}]}'
    run_script alert self syslog
    [[ "$output" == *"warning: host 6"*"template 8"* ]]
    q "assert d['state']['host'][0]['parentTemplates']==[{'templateid':'7'}] and d['state']['action']==[] and d['state']['mediatype']==[]"
    [ ! -e "$ALERT_STATE" ]
}

@test "alert remove 重跑時不重複建立已刪除的介面" {
    export FAKE_ROUNDTRIP=1 FAKE_REMOVE_FAIL=hostgroup.delete FAKE_RETRY=1
    printf 'LAB_DNS_SERVER=192.0.2.1\nLAB_DNS_NAME=nas.example.test\nLAB_DNS_EXPECT=192.0.2.2\n' > "$ALERT_CONFIG"
    export FAKE_OBJECTS='{"host":[{"hostid":"7","host":"Lab DNS","description":"old","hostgroups":[],"parentTemplates":[],
       "interfaces":[{"interfaceid":"50","type":"1","main":"1","useip":"1","ip":"192.0.2.8","dns":"","port":"10050"}],
       "tags":[{"tag":"managed-by","value":"zabbix-alert"}],"macros":[]}]}'
    export FAKE_DROP_INTERFACES=7
    run_script alert dns
    q "rows=d['state']['host'][0]['interfaces']
assert d['first_exit']!=0 and len(rows)==1 and rows[0]['ip']=='192.0.2.8', rows"
    [ ! -e "$ALERT_STATE" ]
}

@test "alert remove 還原 Host down 觸發條件原有的依賴" {
    export FAKE_ROUNDTRIP=1
    printf 'LAB_DNS_SERVER=192.0.2.1\nLAB_DNS_NAME=nas.example.test\nLAB_DNS_EXPECT=192.0.2.2\n' > "$ALERT_CONFIG"
    export FAKE_OBJECTS='{"host":[{"hostid":"7","host":"Lab DNS","description":"old","hostgroups":[],"parentTemplates":[],"interfaces":[],
       "tags":[{"tag":"managed-by","value":"zabbix-alert"}],"macros":[]}],
      "template":[{"templateid":"11","host":"Node extras by Prom"}],
      "trigger":[
       {"triggerid":"8","hostid":"7","description":"Lab DNS: recent query failure","expression":"0","priority":"0","status":"0"},
       {"triggerid":"20","hostid":"11","description":"Other","expression":"0","status":"0"},
       {"triggerid":"21","hostid":"11","description":"Host down: no response for 3m","expression":"0","status":"0",
        "tags":[{"tag":"lab-mail","value":"host-down"}],"dependencies":[{"triggerid":"20"}]},
       {"triggerid":"22","hostid":"11","description":"Untagged","expression":"0","status":"0"}]}'
    run_script alert dns
    q "rows={t['triggerid']:t for t in d['applied']['trigger']}
assert sorted(x['triggerid'] for x in rows['21']['dependencies'])==['20','8'], rows['21']
assert not rows['22'].get('dependencies'), rows['22']
assert d['initial']==d['state'], d['state']"
}

@test "setup 和 alert 不得繞過狀態紀錄直接呼叫寫入 API" {
    python3 - /repo/monitor/zabbix/zabbix-setup.py /repo/monitor/zabbix/zabbix-alert.py <<'PY'
import ast
import sys

bad = []
for path in sys.argv[1:]:
    for node in ast.walk(ast.parse(open(path).read())):
        if not (isinstance(node, ast.Call) and getattr(node.func, "id", "") == "call" and node.args):
            continue
        method = getattr(node.args[0], "value", "")
        verb = str(method).partition(".")[2]
        writes = verb in ("create", "update", "delete") or verb.startswith("mass")
        if writes and "current_passwd" not in ast.dump(node):
            bad.append(f"{path}:{node.lineno}: {method}")
assert not bad, bad
PY
}

@test "trigger prototype 修改前記錄展開後的原值" {
    python3 - /repo/monitor/zabbix "$D/setup.json" <<'PY'
import copy
import sys

sys.path.insert(0, sys.argv[1])
import zabbix_state

row = {"triggerid": "5", "recovery_mode": "1", "recovery_expression": "{1}<90",
       "tags": [{"tag": "scope", "value": "capacity"}],
       "functions": [{"functionid": "1", "itemid": "3", "function": "max", "parameter": "$,15m"}],
       "items": [{"itemid": "3", "hostid": "10", "key_": "fs[/]"}], "hosts": [{"hostid": "10", "host": "Tpl"}]}


def call(method, params, auth=None):
    if method == "user.get":
        return []
    if method == "triggerprototype.get":
        assert params["triggerids"] == ["5"] and {"selectTags", "selectFunctions", "selectItems", "selectHosts"} <= params.keys()
        return [copy.deepcopy(row)]
    assert method == "triggerprototype.update", method
    return {}


state = zabbix_state.State(sys.argv[2], call, print, lambda: False)
state.write("triggerprototype.update", {"triggerid": "5", "tags": [], "recovery_mode": "1",
                                        "recovery_expression": "x"}, None)
saved = state.data["before"]["triggerprototype"]["5"]
assert saved == {"triggerid": "5", "tags": [{"tag": "scope", "value": "capacity"}], "recovery_mode": "1",
                 "recovery_expression": "max(/Tpl/fs[/],15m)<90"}, saved
PY
}

@test "setup remove 還原 trigger prototype 的標籤與恢復條件" {
    export FAKE_OBJECTS='{"triggerprototype":[{"triggerid":"5","hostid":"10","recovery_mode":"1",
      "recovery_expression":"x","tags":[{"tag":"lab-mail","value":"disk-full"}]}]}'
    export SETUP_STATE="$D/setup.json"
    echo '{"created":{},"links":{},"before":{"triggerprototype":{"5":{"triggerid":"5","recovery_mode":"0","recovery_expression":"","tags":[]}}}}' > "$SETUP_STATE"
    run_remove setup
    q "row=d['state']['triggerprototype'][0]
assert (row['recovery_mode'],row['recovery_expression'],row['tags'])==('0','',[]), row"
    [ ! -e "$SETUP_STATE" ]
}

@test "alert 不改寫讀不回原值的 secret 巨集" {
    printf 'LAB_DNS_SERVER=192.0.2.1\nLAB_DNS_NAME=nas.example.test\nLAB_DNS_EXPECT=192.0.2.2\n' > "$ALERT_CONFIG"
    export FAKE_OBJECTS='{"host":[{"hostid":"7","host":"Lab DNS","description":"old","hostgroups":[],"parentTemplates":[],"interfaces":[],
       "tags":[{"tag":"managed-by","value":"zabbix-alert"}],"macros":[{"hostmacroid":"9","hostid":"7","macro":"{$LAB_DNS_SERVER}","value":"kept","type":"1"}]}]}'
    run_script alert dns
    q "assert not find('usermacro.update'), find('usermacro.update')
assert d['state']['host'][0]['macros'][0]['value']=='kept'" 1
    [[ "$output" == *"secret macro"*'{$LAB_DNS_SERVER}'* ]]
}

@test "host 和 template 更新會丟掉 secret 巨集時拒絕寫入，保留時照常" {
    python3 - /repo/monitor/zabbix "$D/setup.json" <<'PY'
import sys

sys.path.insert(0, sys.argv[1])
import zabbix_state

secret = {"hostmacroid": "9", "macro": "{$S}", "type": "1"}
plain = {"hostmacroid": "8", "macro": "{$P}", "value": "1", "type": "0"}
writes = []


def call(method, params, auth=None):
    if method == "user.get":
        return []
    obj, _, verb = method.partition(".")
    if verb == "get":
        key = "hostid" if obj == "host" else "templateid"
        return [{key: "5", "macros": [dict(secret), dict(plain)], "hostgroups": [], "parentTemplates": []}]
    writes.append(method)
    return {}


state = zabbix_state.State(sys.argv[2], call, print, lambda: False)
for obj in ("host", "template"):
    for macros in ([plain], [dict(secret, value="new"), plain]):
        try:
            state.write(obj + ".update", {obj + "id": "5", "macros": macros}, None)
        except zabbix_state.StateError as e:
            assert "{$S}" in str(e), e
        else:
            raise AssertionError(f"{obj} {macros} was written")
    assert not writes, writes
    state.write(obj + ".update", {obj + "id": "5", "macros": [secret, plain]}, None)
    assert writes == [obj + ".update"], writes
    writes.clear()
PY
}

@test "setup 在改 Admin 密碼前就記下儀表板，之後監控項被換掉仍能還原" {
    export FAKE_ROUNDTRIP=1 FAKE_LOGIN_FAILS=1 FAKE_RELINK_ON_PASSWD=50
    export ACCESS_FILE="$D/access" NODES_FILE="$D/nodes.yml" SETUP_STATE="$D/setup.json"
    export LDAP_HOST=192.0.2.10 LDAP_BASE_DN=dc=example,dc=com LDAP_BIND_USER=reader
    printf 'bind' > "$D/ldap_bind_password"
    printf 'admins lab-admins super\nlab lab-users node-.*\n' > "$ACCESS_FILE"
    printf -- "- targets: ['192.0.2.21:9100']\n  labels: {host: node-1}\n" > "$NODES_FILE"
    export FAKE_OBJECTS='{"host":[{"hostid":"6","host":"Zabbix server","hostgroups":[],"parentTemplates":[],"macros":[],"interfaces":[]}],
      "item":[{"itemid":"50","hostid":"6","key_":"vm.memory.util"}],
      "dashboard":[{"dashboardid":"1","name":"Global view","pages":[{"widgets":[{"type":"gauge","fields":[{"type":"4","name":"itemid.0","value":"50"}]}]}]}]}'
    run_script setup
    q "assert find('user.update')
fields=d['state']['dashboard'][0]['pages'][0]['widgets'][0]['fields']
assert [f['value'] for f in fields]==['500'], d['state']['dashboard']"
}

@test "腳本自己建立的主機與範本，secret 巨集同樣不得丟掉" {
    python3 - /repo/monitor/zabbix "$D/setup.json" <<'PY'
import sys

sys.path.insert(0, sys.argv[1])
import zabbix_state

secret = {"hostmacroid": "9", "macro": "{$S}", "type": "1"}
writes = []


def call(method, params, auth=None):
    if method == "user.get":
        return []
    obj, _, verb = method.partition(".")
    if verb == "get":
        return [dict(secret)] if obj == "usermacro" else [{"macros": [dict(secret)]}]
    writes.append(method)
    return {}


state = zabbix_state.State(sys.argv[2], call, print, lambda: False)
state.data["created"] = {"host": ["5"], "template": ["5"], "usermacro": ["9"]}
for method, params in (("host.update", {"hostid": "5", "macros": []}),
                       ("template.update", {"templateid": "5", "macros": []}),
                       ("usermacro.update", {"hostmacroid": "9", "value": "x"})):
    try:
        state.write(method, params, None)
    except zabbix_state.StateError as e:
        assert "{$S}" in str(e), e
    else:
        raise AssertionError(f"{method} was written")
assert not writes, writes
PY
}

@test "提前拍下的儀表板原值只有實際寫入後才會還原" {
    python3 - /repo/monitor/zabbix "$D/setup.json" <<'PY'
import copy
import sys

sys.path.insert(0, sys.argv[1])
import zabbix_state

rows = {i: {"dashboardid": i, "name": "old", "private": "1", "users": [], "userGroups": [], "pages": []}
        for i in ("1", "7")}


def call(method, params, auth=None):
    if method == "user.get":
        return []
    if method == "dashboard.get":
        return [copy.deepcopy(rows[params["dashboardids"][0]])]
    assert method == "dashboard.update", method
    rows[params["dashboardid"]].update(params)
    return {}


state = zabbix_state.State(sys.argv[2], call, print, lambda: False)
for ident in rows:
    state.keep_dashboard(ident, None)
assert not state.data["before"].get("dashboard"), state.data["before"]
rows["1"]["name"] = "changed"
state.write("dashboard.update", {"dashboardid": "1", "name": "new", "private": "0", "users": [], "userGroups": [],
                                 "pages": []}, None)
assert list(state.data["before"]["dashboard"]) == ["1"], state.data["before"]
assert state.data["before"]["dashboard"]["1"]["name"] == "old", state.data["before"]
PY
}
