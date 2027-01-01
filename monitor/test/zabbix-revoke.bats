#!/usr/bin/env bats

setup() {
    D=$(mktemp -d)
    CLI="$BATS_TEST_DIRNAME/../zabbix/zabbix-revoke.py"
    export ZBX_PASSWORD_FILE="$D/password" SYSLOG_HOST=127.0.0.1
    export ZBX_ENTRY_CLOSED=1
    unset ZBX_ADMIN
    printf 'Example-secret-927!\n' > "$ZBX_PASSWORD_FILE"
    python3 "$BATS_TEST_DIRNAME/zabbix-revoke-fake.py" "$D" >"$D/server.log" 2>&1 3>&- &
    PID=$!
    for i in {1..200}; do
        [ ! -f "$D/ports" ] || break
        sleep .02
    done
    read -r port SYSLOG_PORT closed < "$D/ports"
    export SYSLOG_PORT ZBX_URL="http://127.0.0.1:$port/api_jsonrpc.php"
    [ -f "$CLI" ]
}

teardown() {
    kill "$PID" 2>/dev/null || true
    wait "$PID" 2>/dev/null || true
    local rc=0
    grep -Fq 'Example-secret-927!' "$D/messages" && rc=1
    rm -rf -- "$D"
    return "$rc"
}

q() {
    python3 - "$D" "$1" <<'PY'
import json, re, sys
from pathlib import Path
root = Path(sys.argv[1])
path = root / 'state'
d = json.loads(path.read_text())
directory = d['userdirectory'][0]
f = directory['search_filter']
users = {u['userid']: u for u in d['user']}
cats = [u for u in users.values() if u['username'].strip().casefold() == 'cat']
tokens = {t['name'] for t in d['token']}
calls = d['calls']
methods = [m for m,p in calls]
writes = [m for m in methods if not m.endswith(('.get','.login','.logout','.version'))]
def params(method):
    return [p for m,p in calls if m == method]
def ids(method):
    return [str(i) for p in params(method) for i in p]
def block(*names):
    return '(&(%{attr}=%{user})(!(|' + ''.join('(uid='+n+')' for n in names) + ')))'
def logged_out():
    assert methods.count('user.login') == methods.count('user.logout') > 0 and not d['sessions'], methods
lock = "zabbix-revoke lock"
refs = dict(user_ref_attr="uid", group_filter="(&(memberUid=%{user})(memberUid=%{ref}))")
def locked():
    assert writes[0]=="usergroup.create" and writes[-1]=="usergroup.delete", writes
    assert not any(g["name"]==lock for g in d["usergroup"])
    assert ids("usergroup.delete")==[str(80+i) for i in range(len(params("usergroup.create")))]
    for p in params("usergroup.create"):
        assert (p if isinstance(p,dict) else p[0])["name"]==lock
    return [m for m in writes if not m.startswith("usergroup.")]
def cutoff():
    changes=params("userdirectory.update")
    assert refs.items() <= changes[0].items()
    assert writes.index("userdirectory.update") < writes.index("user.provision")
    assert set(ids("user.provision"))==set("456")
    start=len(methods)-methods[::-1].index("user.provision")
    end=methods.index("token.delete")
    start=methods.index("user.get",start,end)+1
    for table in ("token","dashboard","map"):
        assert table+".get" in methods[start:end], methods
def stale_lock():
    d["usergroup"].append(dict(name=lock,usrgrpid="75",users_status="0",gui_access="0"))
def clean():
    locked()
    assert not cats and all(str(r['userid']) == '1' for t in ('dashboard','map') for r in d[t])
    assert {'11','12','13'} <= set(ids('token.delete'))
    assert {'4','5','6'} <= set(ids('user.delete'))
    assert {'protected','unrelated'} <= tokens
    logged_out()
exec(sys.argv[2])
path.write_text(json.dumps(d))
PY
}

invoke() {
    local rc="$1"
    shift
    run python3 "$CLI" "$@" </dev/null
    [[ "$output" != *Example-secret-927* && "$output" != *Traceback* ]]
    [ "$status" -eq "$rc" ]
}

change() {
    local rc="$1"
    shift
    invoke "$rc" --yes "$@"
}

readonly_calls() {
    q 'assert not writes, writes
assert not d["sessions"]'
}

failed_step() {
    [[ "$output" =~ 停在第[[:space:]]*[0-9]+[[:space:]]*步 && "$output" == *已完成* && "$output" == *目前狀態* && "$output" == *重跑同一個指令即可* ]]
}

@test "preview suspend 列出變體、物件、token 擁有者、損失、管理者人數與步驟" {
    invoke 0 preview suspend CaT
    for word in cat CAT Cat mine spaced trailing delegated example protected zbx-provision ExampleBoard ExampleMap 個人設定; do
        [[ "$output" == *"$word"* ]]
    done
    [[ "$output" =~ 管理者[^0-9]*1 && "$output" == *排除* && "$output" == *刪* && "$output" == *驗證* ]]
    readonly_calls
    q 'logged_out()'
    [ ! -s "$D/messages" ]
}

@test "preview remove 和 restore 不寫入也不送紀錄" {
    unset SYSLOG_HOST
    invoke 0 preview remove cat --groups team
    [[ "$output" == *team* && "$output" == *LDAP* && "$output" == *ExampleMap* ]]
    q 'directory["search_filter"]=block("cat")'
    invoke 0 preview restore cat
    [[ "$output" == *排除* && "$output" == *ExampleBoard* ]]
    readonly_calls
    q 'logged_out()'
    [ ! -s "$D/messages" ]
}

@test "帳號拒絕空白、注入、非 ASCII、非法開頭與超長輸入" {
    for name in '' ' cat' 'cat ' 'cat)(uid=*' '貓' '.example' '-example' "$(printf '%065d' 1)"; do
        change 2 suspend "$name"
    done
    readonly_calls
}

@test "合法 64 字元帳號轉小寫，未登入也能停權，重跑成功" {
    name="A._-$(printf '%060d' 1)"
    change 0 suspend "$name"
    change 0 suspend "$name"
    q "assert f==block('${name,,}') and not params('user.delete')
logged_out()"
}

@test "缺 LDAP 目錄拒絕" {
    q 'directory["name"]="Example"'
    change 1 suspend cat
    readonly_calls
}

@test "LDAP 名稱相同但 idp_type 不符拒絕" {
    q 'directory["idp_type"]="2"'
    change 1 suspend cat
    readonly_calls
}

@test "自訂或偽裝成排除清單的 filter 都不覆寫" {
    for filter in '(uid=%{user})' '(&(%{attr}=%{user})(!(|(uid=*)))))' '(&(%{attr}=%{user})(!(|(cn=cat))))'; do
        q "directory['search_filter']='$filter'"
        change 1 suspend cat
        change 1 remove cat --groups team
        change 1 restore cat
    done
    readonly_calls
}

@test "接受預設 filter 且同時修正目標目錄的群組比對" {
    q 'directory["search_filter"]="(%{attr}=%{user})"'
    change 0 suspend cat
    q 'assert f==block("cat")
assert params("userdirectory.update")==[{"userdirectoryid":"8","search_filter":f,**refs}]
assert d["userdirectory"][1]["search_filter"]=="custom"'
}

@test "LDAP 操作者自己含空白大小寫變體拒絕" {
    export ZBX_ADMIN=" CAT"
    q 'd["operator"]=" CAT"'
    change 1 suspend cAt
    readonly_calls
    q 'logged_out()'
}

@test "guest 即使是 LDAP 帳號也拒絕" {
    q 'users["2"]["userdirectoryid"]="8"'
    change 1 suspend GuEsT
    readonly_calls
}

@test "操作者另有其人仍拒絕內建 Admin、guest 與佈建帳號" {
    export ZBX_ADMIN=example
    q 'd["operator"]="example"
users["7"]["roleid"]="3"
directory["search_filter"]=block("admin","guest","zbx-provision")'
    for name in ADMIN GuEst Zbx-Provision; do
        change 1 suspend "$name"
        change 1 restore "$name"
    done
    q 'directory["search_filter"]=""'
    for name in ADMIN GuEst Zbx-Provision; do
        change 1 remove "$name" --groups team
    done
    readonly_calls
}

@test "排除所有變體後，guest、非超級管理者、任一群組禁用或禁止網頁都不算" {
    q 'users["2"]["roleid"]="3"
users["7"]["roleid"]="2"
users["1"]["groups"]=["0","4"]'
    change 1 suspend cat
    [[ "$output" == *管理者* ]]
    q 'users["1"]["groups"]=["0","5"]'
    change 1 suspend cat
    change 1 remove cat --groups lab
    q 'directory["search_filter"]=block("cat")'
    change 1 restore cat
    readonly_calls
}

@test "只剩本機管理者時警告但放行" {
    change 0 suspend cat
    [[ "$output" == *警告* && "$output" == *本機* ]]
}

@test "LDAP 管理者仍能登入時計入剩餘人數" {
    q 'd["user"].append(dict(users["7"],userid="8",username="SecondOperator",roleid="19"))'
    invoke 0 preview suspend cat
    [[ "$output" =~ 管理者[^0-9]*2 && "$output" == *Admin* && "$output" == *SecondOperator* ]]
    [[ "$output" =~ 不認得|陌生|不熟悉|不明|不認識 ]]
}

fill_filter() {
    q "names=['a'*64,'b'*64,'c'*64]
n=$1-len(block(*names,'','cat'))
directory['search_filter']=block(*names,'d'*n)
assert 0<n<=64"
}

@test "排除 filter 恰好 255 字元放行並保留原名單" {
    fill_filter 255
    change 0 suspend cat
    q 'assert len(f)==255 and set(re.findall(r"\(uid=([a-z]+)\)",f))=={"a"*64,"b"*64,"c"*64,"d"*(255-len(block("a"*64,"b"*64,"c"*64,"","cat"))),"cat"}'
}

@test "排除 filter 256 字元動手前拒絕並說明 LDAP 和 restore" {
    fill_filter 256
    change 1 suspend cat
    [[ "$output" == *255* && "$output" == *LDAP* && "$output" == *restore* ]]
    readonly_calls
}

@test "非 tty 即使有正確輸入也要 --yes，先印預覽" {
    run python3 "$CLI" suspend cat <<<cat
    [ "$status" -eq 2 ]
    [[ "$output" == *ExampleBoard* && "$output" == *--yes* ]]
    readonly_calls
    q 'logged_out()'
}

@test "tty 預覽後輸入錯名取消，輸入帳號才執行" {
    for answer in wrong cat; do
        run python3 - "$CLI" "$answer" <<'PY'
import os, pty, subprocess, sys
master, slave = pty.openpty()
os.write(master, (sys.argv[2]+'\n').encode())
p = subprocess.run([sys.executable,sys.argv[1],'suspend','cat'],stdin=slave,timeout=15)
sys.exit(p.returncode)
PY
        [[ "$output" == *ExampleBoard* ]]
        if [ "$answer" = wrong ]; then
            [ "$status" -ne 0 ]
            readonly_calls
        else
            [ "$status" -eq 0 ]
            q 'clean()'
        fi
    done
}

@test "缺 SYSLOG_HOST 會阻擋所有寫入，--no-syslog 顯示全部紀錄並回傳 4" {
    unset SYSLOG_HOST
    change 2 suspend cat
    [[ "$output" == *SYSLOG_HOST* ]]
    change 2 remove cat --groups team
    change 2 restore cat
    readonly_calls
    invoke 4 --yes --no-syslog suspend cat
    audit_screen created_tokens=keep
    q 'clean()'
    [ ! -s "$D/messages" ]
}

@test "命令列禁止密碼且錯誤訊息不洩漏" {
    invoke 2 --password 'Example-secret-927!' check
    q 'assert not calls'
}

@test "明確指定 URL、管理者和密碼檔優先於環境變數" {
    url="$ZBX_URL"
    pw="$ZBX_PASSWORD_FILE"
    export ZBX_URL="http://127.0.0.1:$closed/" ZBX_ADMIN=wrong ZBX_PASSWORD_FILE="$D/missing"
    invoke 0 --url "$url" --admin Admin --password-file "$pw" check
    q 'logged_out()'
}

@test "登入失敗不重試，不輸出錯誤內的密碼" {
    q 'd["fail"]["user.login"]=1'
    change 1 suspend cat
    q 'assert methods.count("user.login")==1'
    [[ "$output" == *登入失敗* && "$output" != *injected* ]]
    readonly_calls
}

@test "預查 API 失敗仍登出且零寫入" {
    q 'd["fail"]["map.get"]=1'
    change 1 suspend cat
    readonly_calls
    q 'logged_out()'
}

@test "suspend 先排除再撤 token、轉移、刪除，最後重讀且重跑冪等" {
    change 0 suspend CAT
    [[ "$output" == *delegated* && "$output" == *example* && "$output" == *警告* && "$output" == *ExampleBoard* ]]
    [[ "$output" =~ \[1/[0-9]+\].*ok ]]
    q 'clean()
assert f==block("cat") and tokens=={"delegated","protected","unrelated"}
assert set(ids("token.delete"))=={"11","12","13"}
cutoff()
assert locked()[0]=="userdirectory.update"
assert set(locked())=={"user.provision","userdirectory.update","token.delete","dashboard.update","map.update","user.delete"}
for m in ("map.update","dashboard.update"):
    assert max(i for i,v in enumerate(writes) if v=="token.delete") < writes.index(m) < writes.index("user.delete")
tail=methods[len(methods)-methods[::-1].index("user.delete"):]
assert "userdirectory.get" in tail and "user.get" in tail'
    change 0 suspend cat
    q 'clean()
assert f==block("cat") and "delegated" in tokens'
}

@test "明確要求也刪一般使用者的代建 token，保留 zbx-provision 和無關 token" {
    change 0 suspend cat --revoke-created-tokens
    q 'clean()
assert tokens=={"protected","unrelated"} and set(ids("token.delete"))=={"11","12","13","14"}'
}

@test "加入排除失敗時不刪任何東西" {
    q 'd["fail"]["userdirectory.update"]=1'
    change 1 suspend cat
    failed_step
    q 'assert locked()==["userdirectory.update"] and not f
logged_out()'
}

@test "轉移中途失敗保留排除，列出進度且重跑完成" {
    q 'd["fail"]["map.update"]=1'
    change 1 suspend cat
    failed_step
    q 'assert f==block("cat") and cats and "user.delete" in locked() and "dashboard.update" in writes
logged_out()'
    change 0 suspend cat
    q 'clean()'
}

@test "已切斷存取但 token.delete 回應遺失，保留帳號可重跑" {
    q 'd["disconnect"]="token.delete"'
    change 1 suspend cat
    failed_step
    q 'assert f==block("cat") and len(cats)==3 and "user.delete" not in locked()
assert all(u["groups"]==["4"] for u in cats)
logged_out()
del d["disconnect"]'
    change 0 suspend cat
    q 'clean()'
}

@test "第 2 次 userdirectory.get 失敗時不誤報成功" {
    q 'd["fail"]["userdirectory.get"]=2'
    change 1 suspend cat
    failed_step
    q 'assert not locked()
logged_out()'
}

@test "排除寫入未生效時驗證失敗" {
    q 'd["ignore_filter"]=True'
    change 1 suspend cat
    q 'assert not f and locked()==["userdirectory.update"]
logged_out()'
}

@test "同時登入兩次會重讀並清掉新增 token、地圖與變體" {
    q 'd["races"]=2'
    change 0 suspend cat
    q 'clean()
assert {"101","102"} <= set(ids("token.delete")) and d["races"]==0
assert {"101","102"} <= set(ids("user.provision"))'
}

@test "連續同時登入最多三輪，仍有帳號則失敗" {
    q 'd["races"]=4'
    change 1 suspend cat
    q 'assert f==block("cat") and cats and d["races"]==1
assert set(ids("user.provision"))=={"4","5","6","104","103"}
locked()
logged_out()'
}

@test "remove 必須指定群組且每一個都要有對應 LDAP 群組" {
    change 2 remove cat
    change 2 remove cat --groups team,missing
    change 2 remove cat --groups Local
    readonly_calls
}

@test "remove 未登入時無事可做，正在停權者拒絕" {
    change 0 remove unseen --groups lab
    [[ "$output" == *帳號* && "$output" == *工作階段* && "$output" == *下次登入* && "$output" == *LDAP* ]]
    q 'directory["search_filter"]=block("cat")'
    change 1 remove cat --groups team
    readonly_calls
}

@test "remove 任一變體仍在指定群組就停在 provision" {
    q 'd["after"]={"4":["1"],"5":["1","2"],"6":["1"]}'
    change 1 remove cat --groups team
    [[ "$output" == *LDAP* && "$output" == *suspend* && "$output" == *team* ]]
    q 'assert set(locked())=={"user.provision"} and set(ids("user.provision"))=={"4","5","6"}
assert len(cats)==3 and len(tokens)==6
logged_out()'
}

@test "remove 全部變體都重讀後才清除，不排除、只撤銷本人及代建給超級管理者的 token" {
    admin_token
    q 'd["after"]={i:["3"] for i in "456"}'
    change 0 remove cat --groups lab,team
    q 'clean()
assert "userdirectory.update" not in writes and "delegated" in tokens and "power" not in tokens
assert set(ids("user.provision"))=={"4","5","6"}
start=len(methods)-methods[::-1].index("user.provision")
assert "user.get" in methods[start:methods.index("token.delete")]
assert methods.index("token.delete") < methods.index("map.update") < methods.index("user.delete")'
}

@test "remove 任一變體只剩 Disabled 時不再清除" {
    q 'd["after"]={"4":["1"],"5":["4"],"6":["1"]}'
    remove_blocked
}

@test "restore 不在清單時本來就沒有停權" {
    change 0 restore cat
    [[ "$output" =~ 沒有停權|未停權|未被停權|不在停權 ]]
    readonly_calls
}

@test "restore 先清殘留，刪除失敗仍停權，重跑只解除本人" {
    q 'directory["search_filter"]=block("cat","other")
d["fail"]["user.delete"]=1'
    change 1 restore CAT
    failed_step
    q 'assert cats and f==block("cat","other") and locked()[0]=="userdirectory.update"
assert len(params("userdirectory.update"))==1
assert all(u["groups"]==["4"] for u in cats)
cutoff()
logged_out()'
    change 0 restore cat
    [[ "$output" == *LDAP* && "$output" == *登入* && "$output" == *個人設定* && "$output" == *token* ]]
    q 'clean()
assert f==block("other") and locked()[-1]=="userdirectory.update"
last=len(methods)-methods[::-1].index("userdirectory.update")
assert "userdirectory.get" in methods[last:]
deleted=methods.index("user.delete",methods.index("usergroup.delete"))
assert "user.get" in methods[deleted+1:last-1] and "userdirectory.get" in methods[deleted+1:last-1]'
}

@test "restore 最後一人寫空字串，重讀發現未生效要失敗" {
    q 'directory["search_filter"]=block("unseen")
d["ignore_filter"]=True'
    change 1 restore unseen
    q 'assert "userdirectory.update" in writes and f==block("unseen")
d["ignore_filter"]=False'
    change 0 restore unseen
    q 'assert f=="" and not params("user.delete")
logged_out()'
}

@test "check 清單、部分停權、未排除及完全停權，全程只讀不送紀錄" {
    q 'directory["search_filter"]=block("cat","unseen")'
    invoke 0 check
    [[ "$output" == *cat* && "$output" == *unseen* ]]
    invoke 3 check CAT
    [[ "$output" == *排除* && "$output" == *存在* && "$output" == *"LDAP lab"* && "$output" == *"LDAP team"* ]]
    [[ "$output" =~ [Tt]oken[^0-9]*[13] ]]
    invoke 3 check example
    [[ "$output" == *沒有* || "$output" == *未排除* ]]
    invoke 3 check absent
    invoke 0 check unseen
    [[ "$output" == *排除* && "$output" =~ [Tt]oken[^0-9]*0 ]]
    readonly_calls
    q 'logged_out()'
    [ ! -s "$D/messages" ]
}

@test "TCP syslog 開始、各步、結束各一行，格式、長度、控制字元與密碼" {
    q 'd["operator"]=users["1"]["username"]="Example\tAdmin\n" + "x"*80'
    export ZBX_ADMIN=$'Example\tAdmin\n'"$(printf '%080d' 0 | tr 0 x)"
    change 0 suspend CAT
    printf '%s\n' "$output" > "$D/output"
    q 'import time
steps=re.findall(r"\[(\d+)/(\d+)\][^\n]*ok", (root/"output").read_text())
assert steps and [int(i) for i,n in steps]==list(range(1,int(steps[0][1])+1))
for _ in range(100):
    data=(root/"messages").read_bytes()
    if data.count(b"\n")>=len(steps)+2: break
    time.sleep(.01)
lines=data.split(b"\n")
assert lines.pop()==b"" and len(lines)==len(steps)+2
for line in lines:
    assert len(line)<=900 and not re.search(rb"[\x00-\x1f\x7f]",line)
    assert re.fullmatch(rb"<37>[A-Z][a-z]{2} [ 1-3][0-9] [0-9]{2}:[0-9]{2}:[0-9]{2} zabbix zabbix-revoke: action=suspend target=cat operator=Example Admin x{80} created_tokens=keep step=.+ result=ok",line),line'
}

@test "失敗的步驟及結束紀錄都標示 failed" {
    q 'd["fail"]["user.delete"]=1'
    change 1 suspend cat
    failed_step
    for i in {1..100}; do
        [ "$(grep -c 'result=failed' "$D/messages" || true)" -lt 2 ] || break
        sleep .01
    done
    [ "$(grep -c '^<37>.*action=suspend target=cat operator=Admin created_tokens=keep step=.* result=failed' "$D/messages")" -ge 2 ]
}

@test "syslog TCP 送不出去仍完成撤權，rc 4 並列印未送達紀錄" {
    export SYSLOG_PORT="$closed"
    change 4 suspend cat
    [[ "$output" == *警告* && "$output" == *syslog* ]]
    [ "$(grep -c 'action=suspend target=cat operator=Admin created_tokens=keep step=.*result=ok' <<<"$output")" -ge 3 ]
    q 'clean()
assert f==block("cat")'
}

@test "未提供密碼檔時從終端機讀密碼，關閉回顯且登入一次" {
    unset ZBX_PASSWORD_FILE
    run python3 - "$CLI" "$D/password" <<'PY'
import os, pty, select, signal, sys, termios, time
signal.alarm(15)
pid, fd = pty.fork()
if pid == 0:
    os.execv(sys.executable, [sys.executable, sys.argv[1], "check"])
for _ in range(500):
    if not termios.tcgetattr(fd)[3] & termios.ECHO:
        break
    time.sleep(.01)
else:
    raise AssertionError("沒有關閉回顯")
with open(sys.argv[2], "rb") as pw:
    os.write(fd, pw.read())
while select.select([fd], [], [], 5)[0]:
    try:
        data = os.read(fd, 4096)
    except OSError:
        break
    if not data:
        break
    sys.stdout.buffer.write(data)
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
PY
    [ "$status" -eq 0 ]
    [[ "$output" != *Example-secret-927* ]]
    q 'logged_out()
assert methods.count("user.login")==1'
}

@test "remove 清除中途失敗可重跑，不改排除名單" {
    q 'directory["search_filter"]=block("unseen")
d["after"]={i:["1"] for i in "456"}
d["fail"]["user.delete"]=1'
    change 1 remove cat --groups team
    failed_step
    q 'assert cats and f==block("unseen") and "userdirectory.update" not in writes
logged_out()'
    change 0 remove cat --groups team
    q 'clean()
assert f==block("unseen") and "userdirectory.update" not in writes'
}

@test "所有變體 provision 後都無群組時停止清除" {
    q 'd["after"]={i:[] for i in "456"}'
    remove_blocked
}

@test "預覽不可略過本機帳號及自訂 filter 的保護" {
    invoke 1 preview suspend zbx-provision
    q 'directory["search_filter"]="(uid=%{user})"'
    invoke 1 preview suspend cat
    readonly_calls
    [ ! -s "$D/messages" ]
}

@test "比對帳號會去掉兩端空白並使用 Unicode casefold" {
    q 'users["7"]["username"]="  ſample  "'
    change 0 suspend SAMPLE
    q 'assert f==block("sample") and "7" not in users and "7" in ids("user.delete")
assert len(cats)==3 and "protected" in tokens
logged_out()'
}

@test "provision 呼叫失敗不繼續刪 token 或轉移物件" {
    q 'd["fail"]["user.provision"]=1'
    change 1 remove cat --groups team
    failed_step
    q 'assert locked()==["user.provision"] and len(cats)==3 and len(tokens)==6
logged_out()'
}

remove_blocked() {
    change 1 remove cat --groups team
    [[ "$output" == *LDAP* && "$output" == *連* && "$output" == *群組* && "$output" == *重跑* && "$output" == *suspend* ]]
    q 'assert set(locked())=={"user.provision"} and set(ids("user.provision"))==set("456")
assert len(cats)==3 and len(tokens)==6
logged_out()'
}

audit_screen() {
    printf '%s\n' "$output" > "$D/output"
    q "data=(root/'output').read_text()
lines=[line for line in data.splitlines() if 'zabbix-revoke: action=' in line]
steps=re.findall(r'\\[(\\d+)/(\\d+)\\][^\\n]*ok',data)
assert steps and len(lines)==int(steps[0][1])+2
assert all(' $1 ' in line and line.endswith(' result=ok') for line in lines)
assert [line.split(' step=')[1].split()[0] for line in lines]==['start']+[i for i,n in steps]+['end']"
}

@test "底線可開頭，也能讀回排除清單" {
    change 0 suspend _Example
    q 'assert f==block("_example")'
    invoke 0 check _example
    change 0 restore _Example
    q 'assert not f'
}

@test "群組逐項驗證，拒絕時不回印原值" {
    for bad in 'bad value' 'bad*' 'bad/abc' 'bad貓' 'bad)' $'bad\nvalue' ' bad' 'bad '; do
        change 2 remove cat --groups "team,$bad"
        [[ "$output" != *bad* ]]
    done
    change 2 remove cat --groups team,,lab
    readonly_calls
}

@test "合法群組名稱與原本就不在群組的提示" {
    q 'd["usergroup"].append(dict(d["usergroup"][1],usrgrpid="20",name="LDAP _A.0-x"))
d["after"]={i:["1"] for i in "456"}'
    change 0 remove cat --groups _A.0-x,team
    [[ "$output" == *_A.0-x* && "$output" =~ 原本|本來|已不在|原先 ]]
    q 'clean()'
    for i in {1..100}; do
        grep -q 'step=end ' "$D/messages" && break
        sleep .01
    done
    q 'lines=(root/"messages").read_text().splitlines()
assert lines and any("step=end " in l for l in lines)
assert all("action=remove " in l and " groups=_A.0-x,team " in l for l in lines)'
}

fresh_inventory() {
    q 'd["on_provision"]={"token":[t for t in d["token"] if t["userid"] not in set("456")]+[dict(tokenid="31",name="later",userid="4",creator_userid="4",status="0")]}
for table,key in (("dashboard","dashboardid"),("map","sysmapid")):
    d["on_provision"][table]=[dict(r,userid="7") for r in d[table]]+[{key:"31","name":"later","userid":"5"}]'
    change 0 "$1" cat
    q 'cutoff()
locked()
assert not cats and "later" not in tokens
assert ids("token.delete")==["31"]
for table,key in (("dashboard","dashboardid"),("map","sysmapid")):
    assert all(r["userid"]==("1" if r[key]=="31" else "7") for r in d[table])
    updates=[r for p in params(table+".update") for r in (p if isinstance(p,list) else [p])]
    assert [r[key] for r in updates]==["31"]
logged_out()'
}

@test "停權以切斷存取後重新清點的資料為準" {
    fresh_inventory suspend
    q 'assert f==block("cat")'
}

@test "恢復前清除殘留以切斷存取後重新清點的資料為準" {
    q 'directory["search_filter"]=block("cat")'
    fresh_inventory restore
    q 'assert not f'
}

@test "切斷存取 API 錯誤只警告，最後刪除成功" {
    q 'd["fail"]["user.provision"]=1'
    change 0 suspend cat
    [[ "$output" == *警告* && "$output" == *"injected user.provision"* ]]
    q 'clean()
assert f==block("cat") and "user.provision" in writes'
}

@test "切斷存取連線中斷仍清除" {
    q 'd["disconnect"]="user.provision"'
    change 0 suspend cat
    [[ "$output" == *警告* ]]
    q 'clean()
assert "user.provision" in writes'
}

@test "刪除遭 action 拒絕，重讀確認已切斷並指示移除引用" {
    q 'd["fail"]["user.delete"]=1
d["reason"]="recipient of ExampleAction"'
    change 1 suspend cat
    failed_step
    [[ "$output" == *"recipient of ExampleAction"* && "$output" =~ 已切斷|已經切斷|存取已中斷 && "$output" == *引用* ]]
    q 'cutoff()
assert len(cats)==3 and all(u["groups"]==["4"] for u in cats)
assert f==block("cat") and locked()[-1]=="user.delete"
assert "user.get" in methods[methods.index("user.delete")+1:]
logged_out()'
    change 0 suspend cat
    q 'clean()'
}

@test "仍有變體可存取且刪除遭報表拒絕不可誤報已切斷" {
    q 'd["after"]={"5":["1","4"]}
d["fail"]["user.delete"]=1
d["reason"]="recipient of ExampleReport"'
    change 1 suspend cat
    [[ "$output" == *警告* && "$output" == *ExampleReport* && "$output" =~ 未.*切斷|無法.*切斷|尚可存取|仍可存取|尚未.*中斷 ]]
    q 'cutoff()
assert locked()[-1]=="user.delete" and users["5"]["groups"]==["1","4"]'
}

@test "未切斷存取時刪 token 和轉移儀表板失敗仍嘗試地圖及刪除，列出所有原因" {
    q 'd["after"]={"5":["1"]}
d["fail"]={"token.delete":1,"dashboard.update":1}'
    change 1 suspend cat
    for reason in "injected token.delete" "injected dashboard.update" "object owner"; do
        [[ "$output" == *"$reason"* ]]
    done
    q 'assert locked()[-1]=="user.delete" and d["map"][0]["userid"]=="1"
assert f==block("cat") and cats
logged_out()'
}

@test "API 原因清除控制字元，最多顯示前三百字" {
    q 'd["fail"]["map.get"]=1
d["reason"]="故障\tA\nB\rC\x1bD\x7fE\x85F"+"例"*310+"END"'
    change 1 suspend cat
    printf '%s\n' "$output" > "$D/output"
    q 'data=(root/"output").read_text()
assert re.search("故障 *A *B *C *D *E *F例{280}",data) and "END" not in data
assert len(data.split("故障",1)[1].rsplit("例",1)[0])+3<=300'
    readonly_calls
}

@test "登出失敗只警告並保留成功或未停權回傳碼" {
    q 'd["fail"]["user.logout"]=1'
    invoke 3 check cat
    [[ "$output" == *警告* && "$output" == *登出* ]]
    q 'd["fail"]["user.logout"]=2'
    change 0 suspend cat
    [[ "$output" == *警告* && "$output" == *登出* ]]
    q 'assert methods.count("user.logout")==2 and not cats and f==block("cat")
locked()'
}

@test "ASCII 終端機的標準輸出與錯誤都能跳脫中文" {
    export PYTHONIOENCODING=ascii:strict
    invoke 0 preview suspend cat
    [[ "$output" == *'\u'* && "$output" == *ExampleBoard* ]]
    invoke 2 --unknown
    [[ "$output" == *'\u'* ]]
    readonly_calls
}

collisions() {
    q 'for uid,name,did,role in (("30","cAT","0","19"),("31","CaT","9","1")):
    d["user"].append(dict(userid=uid,username=name,userdirectoryid=did,roleid=role,groups=["1"]))
    d["token"].append(dict(tokenid=uid,name=name,userid=uid,creator_userid=uid,status="0"))
    d["dashboard"].append(dict(dashboardid=uid,name=name,userid=uid))
    d["map"].append(dict(sysmapid=uid,name=name,userid=uid))'
}

untouched() {
    q 'assert {u["userid"] for u in cats}=={"30","31"}
for uid in ("30","31"):
    assert users[uid]["groups"]==["1"]
    for table in ("token","dashboard","map"):
        assert any(r["userid"]==uid for r in d[table])
assert set(ids("user.delete"))==set(ids("user.provision"))==set("456")
assert set(ids("token.delete"))=={"11","12","13"}
locked()
logged_out()'
}

@test "同名本機及其他目錄留待人工確認，仍完成 LDAP 停權" {
    collisions
    q 'users["30"]["roleid"]="1"'
    change 1 suspend cat
    [[ "$output" == *需要人工確認* ]]
    grep 'CaT' <<<"$output" | grep -Eq '非超級管理者|不是超級管理者|超級管理者.*否|一般'
    untouched
    q 'assert f==block("cat")'
}

@test "remove 同名本機與其他目錄僅警告" {
    collisions
    q 'd["after"]={i:["1"] for i in "456"}'
    change 0 remove cat --groups team
    [[ "$output" == *警告* && "$output" == *cAT* && "$output" == *CaT* ]]
    untouched
    q 'assert not f'
}

@test "restore 同名本機與其他目錄僅警告" {
    collisions
    q 'directory["search_filter"]=block("cat")'
    change 0 restore cat
    [[ "$output" == *警告* && "$output" == *cAT* && "$output" == *CaT* ]]
    untouched
    q 'assert not f'
}

admin_token() {
    q 'd["token"].append(dict(tokenid="17",name="power",userid="1",creator_userid="6",status="0"))'
}

@test "預設撤銷代建給角色類型 3 的 token，保留一般與服務帳號並提醒輪替" {
    admin_token
    invoke 0 preview suspend cat
    grep power <<<"$output" | grep -Eq '刪除|撤銷'
    grep delegated <<<"$output" | grep -Eq '警告.*保留|保留.*警告'
    [[ "$output" == *zbx-provision* && "$output" == *輪替* ]]
    readonly_calls
    change 0 suspend cat
    [[ "$output" == *輪替* ]]
    q 'clean()
assert set(ids("token.delete"))=={"11","12","13","17"} and tokens=={"protected","delegated","unrelated"}'
}

@test "預覽與實際明確撤銷代建 token 仍保留服務 token，紀錄選項" {
    admin_token
    invoke 0 preview suspend cat --revoke-created-tokens
    grep delegated <<<"$output" | grep -Eq '刪除|撤銷'
    grep protected <<<"$output" | grep -q '保留'
    [[ "$output" == *輪替* ]]
    readonly_calls
    invoke 4 --yes --no-syslog suspend cat --revoke-created-tokens
    audit_screen created_tokens=revoke
    q 'clean()
assert set(ids("token.delete"))=={"11","12","13","14","17"} and tokens=={"protected","unrelated"}'
}

@test "鎖存在時 preview 和 check 提示，包含指定 break-lock 也不寫入" {
    q 'stale_lock()'
    invoke 0 preview suspend cat
    [[ "$output" =~ 鎖|zabbix-revoke\ lock|執行中 ]]
    invoke 3 check cat
    [[ "$output" =~ 鎖|zabbix-revoke\ lock|執行中 ]]
    invoke 0 --break-lock check
    [[ "$output" =~ 鎖|zabbix-revoke\ lock|執行中 ]]
    readonly_calls
}

@test "鎖名稱衝突只嘗試建立，確認無人執行後才能強制換鎖" {
    q 'stale_lock()'
    change 1 suspend cat
    [[ "$output" == *--break-lock* && "$output" == *確認* && "$output" == *執行* ]]
    q 'assert writes==["usergroup.create"] and not f and len(cats)==3
logged_out()
d["calls"]=[]'
    invoke 0 --break-lock --yes suspend cat
    q 'assert writes[:2]==["usergroup.delete","usergroup.create"]
assert ids("usergroup.delete")==["75","80"] and writes[-1]=="usergroup.delete"
assert not cats and f==block("cat") and not any(g["name"]==lock for g in d["usergroup"])
logged_out()'
}

@test "建立鎖 API 失敗一律停止，零其他寫入" {
    q 'd["fail"]["usergroup.create"]=1'
    change 1 suspend cat
    [[ "$output" == *--break-lock* && "$output" == *確認* && "$output" == *執行* ]]
    q 'assert writes==["usergroup.create"] and not f
logged_out()'
}

@test "釋放鎖失敗只警告且提示 break-lock" {
    q 'd["fail"]["usergroup.delete"]=1'
    change 0 suspend cat
    [[ "$output" == *警告* && "$output" == *--break-lock* ]]
    q 'assert not cats and f==block("cat") and ids("usergroup.delete")==["80"]
assert any(g["name"]==lock for g in d["usergroup"])
logged_out()'
}

@test "取得鎖後少了最後管理者，停止並釋放鎖" {
    q 'users["1"]["groups"]=["4"]
d["on_lock"]={"user":json.loads(json.dumps(d["user"]))}
users["1"]["groups"]=["0"]'
    change 1 suspend cat
    [[ "$output" == *管理者* ]]
    q 'assert not locked() and not f
logged_out()'
}

@test "鎖內重新讀取排除名單與新變體，寫入前再讀一次" {
    q 'd["on_lock"]={"userdirectory":[dict(directory,search_filter=block("other"))],
"user":d["user"]+[dict(users["4"],userid="41",username="cat ")]}'
    change 0 suspend cat
    q 'clean()
assert set(ids("user.provision"))==set(ids("user.delete"))=={"4","5","6","41"}
assert set(re.findall(r"\(uid=([a-z]+)\)",f))=={"cat","other"}
i=methods.index("usergroup.create")
for m in ("user.get","usergroup.get","userdirectory.get","token.get","dashboard.get","map.get"):
    assert m in methods[:i] and m in methods[i+1:methods.index("userdirectory.update")]
assert methods[i+1:methods.index("userdirectory.update")].count("userdirectory.get")>=2'
}

@test "鎖內預查後 filter 再變動，禁止覆寫並解鎖" {
    q 'd["on_lock"]={"change_after_preflight":block("other")}'
    change 1 suspend cat
    q 'assert f==block("other") and not locked()
logged_out()'
}

@test "restore 清除後解除排除前重讀 filter，不能覆寫別人的停權" {
    q 'directory["search_filter"]=block("cat")
d["on_provision"]={"userdirectory":[dict(directory,search_filter=block("cat","other"),**refs)]}'
    change 1 restore cat
    q 'assert f==block("cat","other") and locked().count("userdirectory.update")==1
assert "userdirectory.get" in methods[methods.index("user.provision")+1:]
logged_out()'
}

@test "切斷存取逾時仍會清除並驗證" {
    run python3 - "$CLI" --yes suspend cat <<'PY'
import json, runpy, sys, urllib.request
original = urllib.request.urlopen
def request(req, *args, **kwargs):
    if json.loads(req.data)["method"] == "user.provision":
        print("TimeoutExample")
        raise TimeoutError()
    return original(req, *args, **kwargs)
urllib.request.urlopen = request
sys.argv.pop(0)
runpy.run_path(sys.argv[0], run_name="__main__")
PY
    [ "$status" -eq 0 ]
    [[ "$output" == *TimeoutExample* && "$output" == *警告* && "$output" != *Example-secret-927* && "$output" != *Traceback* ]]
    q 'clean()
assert f==block("cat") and "user.get" in methods[methods.index("user.delete")+1:]'
}

@test "remove 所有變體都只剩 Disabled 時也不得清除" {
    q 'd["after"]={i:["4"] for i in "456"}'
    remove_blocked
}

@test "切斷存取後重讀失敗，仍警告並完成清除" {
    q 'd["on_provision"]={"fail_next":"user.get"}'
    change 0 suspend cat
    [[ "$output" == *警告* && "$output" == *"injected user.get"* ]]
    q 'clean()
assert f==block("cat")'
}

@test "收到非登入 API 的三百字原因只截掉超出部分" {
    q 'd["fail"]["map.get"]=1
d["reason"]="字"*299+"末尾"'
    change 1 suspend cat
    printf '%s\n' "$output" > "$D/output"
    q 'data=(root/"output").read_text()
assert "字"*299+"末" in data and "末尾" not in data'
    readonly_calls
}

@test "所有變體只剩 Disabled 時刪 token 失敗，保留帳號與代建關聯供重跑" {
    admin_token
    q 'd["fail"]["token.delete"]=1'
    change 1 suspend cat
    failed_step
    q 'assert f==block("cat") and len(cats)==3 and all(u["groups"]==["4"] for u in cats)
assert "user.delete" not in locked() and "17" in ids("token.delete")
assert any(t["tokenid"]=="17" and t["creator_userid"]=="6" for t in d["token"])
logged_out()'
    change 0 suspend cat
    q 'clean()
assert "power" not in tokens and ids("token.delete").count("17")==2'
}

@test "仍有變體未切斷時刪 token 失敗，照刪帳號並列出須人工刪除的代建 token" {
    admin_token
    q 'd["after"]={"5":["1","4"]}
d["fail"]["token.delete"]=1'
    change 1 suspend cat --revoke-created-tokens
    [[ "$output" =~ (人工|手動).*刪 && "$output" != *重跑同一個指令即可* ]]
    grep -w power <<<"$output" | grep -qw 17
    grep -w delegated <<<"$output" | grep -qw 14
    q 'clean()
assert {"14","17"} <= set(ids("token.delete"))
assert {t["name"] for t in d["token"] if t["creator_userid"]=="0"}=={"power","delegated","protected"}'
}

unlocked_suspend() {
    invoke 0 --break-lock --yes suspend cat
    [[ "$output" == *警告* && "$output" =~ 不持鎖|無鎖|未持鎖|不加鎖|未取得鎖 ]]
    q "assert not cats and f==block('cat')
assert [m for m in writes if m.startswith('usergroup.')]==$1
assert any(g['usrgrpid']=='75' and g['name']==lock for g in d['usergroup'])
logged_out()"
}

@test "break-lock 遇到有成員的同名群組，保留群組且不持鎖執行" {
    q 'stale_lock()
users["7"]["groups"].append("75")'
    unlocked_suspend '[]'
}

@test "break-lock 遇到主機群組權限時不刪群組且不持鎖執行" {
    q 'stale_lock()
d["usergroup"][-1]["hostgroup_rights"]=[dict(id="9",permission="2")]'
    unlocked_suspend '[]'
}

@test "break-lock 遇到範本群組權限時不刪群組且不持鎖執行" {
    q 'stale_lock()
d["usergroup"][-1]["templategroup_rights"]=[dict(id="9",permission="2")]'
    unlocked_suspend '[]'
}

@test "break-lock 遇到標籤過濾時不刪群組且不持鎖執行" {
    q 'stale_lock()
d["usergroup"][-1]["tag_filters"]=[dict(groupid="9",tag="team",value="lab")]'
    unlocked_suspend '[]'
}

@test "break-lock 刪除遭拒時不持鎖執行，結束不再嘗試刪除" {
    q 'stale_lock()
d["fail"]["usergroup.delete"]=1'
    unlocked_suspend '["usergroup.delete"]'
    q 'assert ids("usergroup.delete")==["75"] and writes[0]=="usergroup.delete"'
}

@test "建立鎖回應遺失時停止，提示先 check 再用 break-lock" {
    q 'd["disconnect"]="usergroup.create"'
    change 1 suspend cat
    [[ "$output" == *check*--break-lock* ]]
    q 'assert writes==["usergroup.create"] and any(g["name"]==lock for g in d["usergroup"])
logged_out()'
}

admin_access() {
    q "d['authentication']['authentication_type']='$1'
d['usergroup'][0]['gui_access']='$2'
d['usergroup'][1]['gui_access']='$3'
users['1']['groups']=['0','1']
users['7'].update(roleid='3',groups=['0','1'])"
    if [ "$4" = none ]; then
        invoke 1 preview suspend cat
        [[ "$output" == *管理者* ]]
    else
        invoke 0 preview suspend cat
        grep '剩餘可用管理者' <<<"$output" | grep -Eq "管理者[^0-9]*1[^0-9]+$4"
    fi
    readonly_calls
}

@test "gui_access 為 0 時依系統預設驗證只計入可登入的管理者" {
    admin_access 0 0 0 Admin
    admin_access 1 0 0 example
}

@test "多群組取最大 gui_access，內部只計本機、LDAP 只計目錄、禁止網頁都不計" {
    admin_access 1 1 0 Admin
    admin_access 0 1 2 example
    admin_access 0 2 1 example
    admin_access 1 2 3 none
}

@test "確認時按 Ctrl-C 顯示已取消，不提示檢查密碼檔且不寫入" {
    run python3 - "$CLI" <<'PY'
import os, pty, signal, sys
signal.alarm(15)
pid, fd = pty.fork()
if pid == 0:
    os.execv(sys.executable, [sys.executable, sys.argv[1], "suspend", "cat"])
data = b""
while "請輸入帳號 cat 確認".encode() not in data:
    data += os.read(fd, 4096)
os.write(fd, b"\x03")
while True:
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    data += chunk
sys.stdout.buffer.write(data)
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
PY
    [ "$status" -ne 0 ]
    [[ "$output" == *已取消* && "$output" != *密碼檔* && "$output" != *Traceback* ]]
    readonly_calls
    q 'logged_out()'
}

@test "任何目錄同名超級管理者都在預覽和停權前攔截" {
    for did in 8 9 0; do
        q "users['5'].update(roleid='19',userdirectoryid='$did')"
        invoke 1 preview suspend CAT
        [[ "$output" == *NAS*zabbix-lockdown.sh*cat* ]]
        change 1 suspend cat
        [[ "$output" == *NAS*zabbix-lockdown.sh*cat* ]]
    done
    readonly_calls
}

@test "鎖定只接受本機超級管理者並保留受保護帳號" {
    for name in Admin guest zbx-provision; do invoke 1 lockdown prepare "$name"; done
    q 'users["1"]["roleid"]="1"'
    invoke 1 lockdown prepare cat
    q 'users["1"].update(roleid="19",userdirectoryid="8")'
    invoke 1 lockdown prepare cat
    readonly_calls
}

@test "prepare 清除全部 token、關閉驗證、修正 Disabled 並可重跑" {
    q 'd["usergroup"][4]["users_status"]="0"'
    invoke 0 lockdown prepare cat
    [[ "$output" == *protected* && "$output" == *saml_auth_enabled* ]]
    invoke 0 lockdown prepare cat
    [[ "$output" != *saml_auth_enabled* ]]
    q 'assert not tokens and d["usergroup"][4]["users_status"]=="1"
assert writes==["token.delete","authentication.update","usergroup.update"]
assert params("authentication.update")==[dict(http_auth_enabled="0",saml_auth_enabled="0",saml_jit_status="0")]'
    grep -q 'action=lockdown .*step=prepare.3 result=ok' "$D/messages"
}

@test "prepare 缺少 Disabled 時建立，HTTP 欄位未提供時略過" {
    q 'del d["usergroup"][4], d["authentication"]["http_auth_enabled"]'
    invoke 0 lockdown prepare cat
    q 'assert d["usergroup"][-1]["users_status"]=="1"
assert "http_auth_enabled" not in params("authentication.update")[0]'
}

lockdown_data() {
    q 'directory["search_filter"]=block("prior")
users["4"]["roleid"]="19"
users["7"]["roleid"]="19"
d["user"].extend([dict(users["1"],userid="8",username="Local2"),
                  dict(users["7"],userid="9",username="Other",userdirectoryid="9")])
d["map"].append(dict(sysmapid="30",name="OtherMap",userid="9"))
d["userdirectory"].append(dict(userdirectoryid="10",name="SAML",idp_type="2"))
d["usergroup"][1]["userdirectoryid"]="9"'
}

@test "clean 清理後本機只留操作者與服務帳號，轉交物件、同步與重新登入" {
    lockdown_data
    invoke 0 lockdown clean cat
    [[ "$output" == *Local2*"Example admin"*Local* ]]
    q 'assert f==block("prior","cat") and refs.items() <= directory.items()
assert users["8"]["groups"]==["4"] and users["8"]["roleid"]=="1"
assert users["2"]["groups"]==["6","4"] and users["2"]["roleid"]=="21"
users["2"]["groups"]=["6","4","0"]
assert not cats and "9" not in users and all(r["userid"]=="1" for r in d["dashboard"]+d["map"])
assert params("user.provision")==[list("456"),["7"]]
assert ids("userdirectory.delete")==["9","10"] and d["usergroup"][1]["userdirectoryid"]=="0"
assert methods.count("user.login")==2 and not d["sessions"]
assert [p["userid"] for p in params("user.update") if "passwd" in p]==["3","1"]
d["calls"]=[]'
    invoke 0 lockdown clean cat
    q 'assert writes==["user.update","user.provision","user.update"]'
}

@test "clean 無法解析時列出原值，只排除對象，拒刪只剩 Disabled 可繼續" {
    q 'directory["search_filter"]="custom"
d["fail"]["user.delete"]=1'
    invoke 0 lockdown clean cat
    [[ "$output" == *custom*警告*Disabled* ]]
    q 'assert f==block("cat") and cats==[users["4"]] and cats[0]["groups"]==["4"]
assert params("user.provision")[-1]==["4","7"]'
}

@test "clean 其他目錄或未停用帳號刪除失敗就停止" {
    lockdown_data
    q 'd["fail"]["user.delete"]=1
d["after"]={"4":["1"]}'
    invoke 1 lockdown clean cat
    q 'd["calls"]=[]
d["fail"]["user.delete"]=4'
    invoke 1 lockdown clean cat
    q 'assert "9" in users and not params("userdirectory.delete")'
}

@test "clean 超長、寫入未生效、重新登入失敗都回傳 1" {
    fill_filter 256
    invoke 1 lockdown clean cat
    readonly_calls
    q 'directory["search_filter"]=""
d["ignore_filter"]=True'
    invoke 1 lockdown clean cat
    q 'd["ignore_filter"]=False
d["fail"]["user.login"]=4'
    invoke 1 lockdown clean cat
    [[ "$output" == *登入失敗* ]]
}

@test "verify 唯讀列出每項不符、LDAP 管理者與人工檢查清單" {
    lockdown_data
    invoke 1 lockdown verify cat
    for label in Local2 token http_auth_enabled saml_auth_enabled user_ref_attr group_filter 排除清單 殘留帳號 example Script1 Action1 Report1 Connector1; do
        [[ "$output" == *"$label"* ]]
    done
    readonly_calls
    invoke 0 lockdown prepare cat
    invoke 0 lockdown clean cat
    q 'd["token"]=[dict(tokenid="40",name="provision",userid="3",creator_userid="1")]
d["calls"]=[]'
    invoke 0 lockdown verify cat
    invoke 4 --no-syslog lockdown verify cat
    readonly_calls
    q 'd["token"][0]["userid"]="1"
users["3"].update(groups=["0"],roleid="1")
d["authentication"]["ldap_userdirectoryid"]="9"
d["usergroup"][4]["users_status"]="0"'
    invoke 1 lockdown verify cat
    [[ "$output" == *Disabled*"API service"*Provisioner*擁有者*預設* ]]
    readonly_calls
}

@test "lockdown API 失敗保留失敗碼並記錄步驟" {
    q 'd["fail"]["token.delete"]=1'
    invoke 1 lockdown prepare cat
    grep -q 'action=lockdown .*step=prepare.1 result=failed' "$D/messages"
    invoke 4 --no-syslog lockdown prepare cat
    invoke 1 --no-syslog lockdown verify cat
}


@test "入口尚未確認關閉時拒絕鎖定" {
    unset ZBX_ENTRY_CLOSED
    invoke 1 lockdown prepare cat
    q 'assert not calls'
}
