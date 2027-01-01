#!/usr/bin/env bats

setup() {
    D="$BATS_TEST_TMPDIR"
    CLI="$BATS_TEST_DIRNAME/../zabbix/zabbix-revoke.py"
    export ZBX_PASSWORD_FILE="$D/password" SYSLOG_HOST=127.0.0.1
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
    ! grep -Fq 'Example-secret-927!' "$D/messages"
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
def clean():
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
    for name in '' ' cat' 'cat ' 'cat)(uid=*' '貓' '.example' '_example' "$(printf '%065d' 1)"; do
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

@test "接受預設 filter 且只更新目標目錄的 search_filter" {
    q 'directory["search_filter"]="(%{attr}=%{user})"'
    change 0 suspend cat
    q 'assert f==block("cat")
assert params("userdirectory.update")==[{"userdirectoryid":"8","search_filter":f}]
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

@test "內建 Admin、佈建服務帳號及任何本機同名變體拒絕" {
    q 'users["5"]["userdirectoryid"]="0"'
    for name in ADMIN Zbx-Provision cat; do
        change 1 suspend "$name"
    done
    change 1 remove cat --groups team
    q 'directory["search_filter"]=block("cat")'
    change 1 restore cat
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
    q 'users["7"]["roleid"]="3"'
    invoke 0 preview suspend cat
    [[ "$output" =~ 管理者[^0-9]*2 ]]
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

@test "缺 SYSLOG_HOST 會阻擋所有寫入，--no-syslog 可略過" {
    unset SYSLOG_HOST
    change 2 suspend cat
    [[ "$output" == *SYSLOG_HOST* ]]
    change 2 remove cat --groups team
    change 2 restore cat
    readonly_calls
    invoke 0 --yes --no-syslog suspend cat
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
assert writes[0]=="userdirectory.update"
assert set(writes)=={"userdirectory.update","token.delete","dashboard.update","map.update","user.delete"}
for m in ("map.update","dashboard.update"):
    assert max(i for i,v in enumerate(writes) if v=="token.delete") < writes.index(m) < writes.index("user.delete")
tail=methods[len(methods)-methods[::-1].index("user.delete"):]
assert "userdirectory.get" in tail and "user.get" in tail'
    change 0 suspend cat
    q 'clean()
assert f==block("cat") and "delegated" in tokens'
}

@test "明確要求才刪代建 token，保留 zbx-provision 和無關 token" {
    change 0 suspend cat --revoke-created-tokens
    q 'clean()
assert tokens=={"protected","unrelated"} and set(ids("token.delete"))=={"11","12","13","14"}'
}

@test "加入排除失敗時不刪任何東西" {
    q 'd["fail"]["userdirectory.update"]=1'
    change 1 suspend cat
    failed_step
    q 'assert writes==["userdirectory.update"] and not f
logged_out()'
}

@test "轉移中途失敗保留排除，列出進度且重跑完成" {
    q 'd["fail"]["map.update"]=1'
    change 1 suspend cat
    failed_step
    q 'assert f==block("cat") and cats and "user.delete" not in writes
logged_out()'
    change 0 suspend cat
    q 'clean()'
}

@test "網路中斷後仍登出，可重跑完成" {
    q 'd["disconnect"]="token.delete"'
    change 1 suspend cat
    failed_step
    q 'assert f==block("cat") and cats
logged_out()
del d["disconnect"]'
    change 0 suspend cat
    q 'clean()'
}

@test "第 2 次 userdirectory.get 失敗時不誤報成功" {
    q 'd["fail"]["userdirectory.get"]=2'
    change 1 suspend cat
    failed_step
    q 'logged_out()'
}

@test "排除寫入未生效時驗證失敗" {
    q 'd["ignore_filter"]=True'
    change 1 suspend cat
    q 'assert not f and "userdirectory.update" in writes
logged_out()'
}

@test "同時登入兩次會重讀並清掉新增 token、地圖與變體" {
    q 'd["races"]=2'
    change 0 suspend cat
    q 'clean()
assert {"101","102"} <= set(ids("token.delete")) and d["races"]==0'
}

@test "連續同時登入最多三輪，仍有帳號則失敗" {
    q 'd["races"]=4'
    change 1 suspend cat
    q 'assert f==block("cat") and cats and d["races"]==1
logged_out()'
}

@test "remove 必須指定群組且每一個都要有對應 LDAP 群組" {
    change 2 remove cat
    change 2 remove cat --groups team,missing
    change 2 remove cat --groups Local
    readonly_calls
}

@test "remove 拒絕未登入或正在停權者" {
    change 1 remove unseen --groups lab
    q 'directory["search_filter"]=block("cat")'
    change 1 remove cat --groups team
    readonly_calls
}

@test "remove 任一變體仍在指定群組就停在 provision" {
    q 'd["after"]={"4":["1"],"5":["1","2"],"6":["1"]}'
    change 1 remove cat --groups team
    [[ "$output" == *LDAP* && "$output" == *suspend* && "$output" == *team* ]]
    q 'assert set(writes)=={"user.provision"} and set(ids("user.provision"))=={"4","5","6"}
assert len(cats)==3 and len(tokens)==6
logged_out()'
}

@test "remove 全部變體都重讀後才清除，不排除、不刪代建 token" {
    q 'd["after"]={i:["3"] for i in "456"}'
    change 0 remove cat --groups lab,team
    q 'clean()
assert "userdirectory.update" not in writes and "delegated" in tokens
assert set(ids("user.provision"))=={"4","5","6"}
start=len(methods)-methods[::-1].index("user.provision")
assert "user.get" in methods[start:methods.index("token.delete")]
assert methods.index("token.delete") < methods.index("map.update") < methods.index("user.delete")'
}

@test "remove provision 後只剩 Disabled 要警告但繼續刪除" {
    q 'd["after"]={i:["4"] for i in "456"}'
    change 0 remove cat --groups team
    [[ "$output" == *警告* && "$output" == *LDAP* && "$output" == *連* ]]
    q 'clean()'
}

@test "restore 不在清單拒絕" {
    change 1 restore cat
    readonly_calls
}

@test "restore 先清殘留，刪除失敗仍停權，重跑只解除本人" {
    q 'directory["search_filter"]=block("cat","other")
d["fail"]["user.delete"]=1'
    change 1 restore CAT
    failed_step
    q 'assert cats and f==block("cat","other") and "userdirectory.update" not in writes
logged_out()'
    change 0 restore cat
    [[ "$output" == *LDAP* && "$output" == *登入* && "$output" == *個人設定* && "$output" == *token* ]]
    q 'clean()
assert f==block("other") and writes[-1]=="userdirectory.update"
assert "userdirectory.get" in methods[methods.index("userdirectory.update")+1:]'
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
    assert re.fullmatch(rb"<37>[A-Z][a-z]{2} [ 1-3][0-9] [0-9]{2}:[0-9]{2}:[0-9]{2} zabbix zabbix-revoke: action=suspend target=cat operator=Example Admin x{80} step=.+ result=ok",line),line'
}

@test "失敗的步驟及結束紀錄都標示 failed" {
    q 'd["fail"]["user.delete"]=1'
    change 1 suspend cat
    failed_step
    for i in {1..100}; do
        [ "$(grep -c 'result=failed' "$D/messages" || true)" -lt 2 ] || break
        sleep .01
    done
    [ "$(grep -c '^<37>.*action=suspend target=cat operator=Admin step=.* result=failed' "$D/messages")" -ge 2 ]
}

@test "syslog TCP 送不出去仍完成撤權，rc 4 並列印未送達紀錄" {
    export SYSLOG_PORT="$closed"
    change 4 suspend cat
    [[ "$output" == *警告* && "$output" == *syslog* ]]
    [ "$(grep -c 'action=suspend target=cat operator=Admin step=.*result=ok' <<<"$output")" -ge 3 ]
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

@test "所有變體 provision 後都無群組時也繼續清除" {
    q 'd["after"]={i:[] for i in "456"}'
    change 0 remove cat --groups team
    [[ "$output" == *警告* && "$output" == *LDAP* ]]
    q 'clean()'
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
    q 'assert writes==["user.provision"] and len(cats)==3 and len(tokens)==6
logged_out()'
}
