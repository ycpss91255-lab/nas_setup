from concurrent.futures import ThreadPoolExecutor
import http.cookiejar
import json
import os
import re
import socketserver
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

WEB = "http://web:8080/"
PASSWORD = Path("/z/secrets/admin_password")
MESSAGES = []


class Receiver(socketserver.StreamRequestHandler):
    def handle(self):
        for line in self.rfile:
            MESSAGES.append(line)


class ApiError(Exception):
    pass


def api(method, params, auth=None):
    body = json.dumps(dict(jsonrpc="2.0", method=method, params=params, id=1)).encode()
    headers = {"Content-Type": "application/json-rpc"}
    if auth:
        headers["Authorization"] = "Bearer " + auth
    with urllib.request.urlopen(urllib.request.Request(WEB + "api_jsonrpc.php", body, headers), timeout=30) as response:
        data = json.load(response)
    if "error" in data:
        raise ApiError(method, data["error"]["data"])
    return data["result"]


def login(name, password=None):
    if password is None:
        password = PASSWORD.read_text().strip() if name == "Admin" else "pw-" + name.strip().lower()
    return api("user.login", {"username": name, "password": password})


def denied(function, *args):
    try:
        function(*args)
    except ApiError as error:
        if not re.search(r"not authorized|session terminated|login|password|credentials|authentication|blocked|permission|access denied",
                         error.args[1], re.I):
            raise
        return True
    return False


def access(auth):
    return api("user.get", {"output": ["userid"], "limit": 1}, auth)


def users(name):
    rows = api("user.get", {"output": ["userid", "username", "userdirectoryid", "roleid"], "selectUsrgrps": ["name"]}, admin)
    return [r for r in rows if r["username"].strip().casefold() == name.casefold()]


def groups():
    row, = users("cat")
    return {g["name"] for g in row["usrgrps"]}


def token(session, label, owner="cat"):
    tokenid, = api("token.create", {"name": label, "userid": users(owner)[0]["userid"]}, session)["tokenids"]
    return api("token.generate", [tokenid], session)[0]["token"]


class Browser:
    def __init__(self, name="cat"):
        self.client = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
        self.client.open(WEB + "index.php", timeout=30).read()
        form = urllib.parse.urlencode(dict(name=name, password="pw-" + name, autologin="1", enter="Sign in"))
        self.client.open(WEB + "index.php", form.encode(), timeout=30).read()

    def active(self):
        try:
            page = self.client.open(WEB + "zabbix.php?action=host.view", timeout=30).read().lower()
        except urllib.error.HTTPError as error:
            if error.code in (401, 403):
                return False
            raise
        if b"signout" in page or b"sign out" in page:
            return True
        if b"password" in page or b"login" in page or b"access denied" in page:
            return False
        raise ValueError("無法辨識網頁登入狀態")


def check(label, condition):
    if not condition:
        raise AssertionError(label)
    print("ok   -", label)


def run_cli(*args):
    result = subprocess.run([sys.executable, "/z/zabbix-revoke.py", "--yes", *args],
                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            text=True, timeout=120)
    if PASSWORD.read_text().strip() in result.stdout:
        raise AssertionError("輸出含管理者密碼")
    return result


def revoke(*args, rc=0):
    result = run_cli(*args)
    if result.returncode != rc:
        raise AssertionError(f"{args} 預期 rc {rc}，得到 {result.returncode}，{result.stdout[-500:]}")


def setup():
    env = dict(os.environ, ACCESS_FILE="/z/access", NODES_FILE="/z/nodes.yml", SECRETS_DIR="/z/secrets",
               LDAP_HOST="ldap.example.test", LDAP_BASE_DN="dc=example,dc=com", LDAP_BIND_USER="ldap-reader",
               TOKEN_FILE="/z/secrets/provision/token", PROVISION_INTERVAL="3600")
    result = subprocess.run([sys.executable, "/z/zabbix-setup.py"], env=env, capture_output=True, timeout=180)
    check("重新執行 setup", result.returncode == 0 and b"setup done" in result.stdout)
    return env


def sync():
    env = setup()
    check("重新執行 setup 後仍停權", denied(login, "cat") and not users("cat"))
    log = Path("/tmp/provision.log")
    with log.open("wb") as out, subprocess.Popen([sys.executable, "-u", "/z/zabbix-provision.py"],
                                                env=env, stdout=out, stderr=subprocess.STDOUT) as process:
        try:
            for _ in range(600):
                match = re.search(r"provisioned (\d+)/(\d+) LDAP users: (.*)", log.read_text())
                if match or process.poll() is not None:
                    break
                time.sleep(.1)
            check("provision 完成一輪", match and match[1] == match[2] and "example=" in match[3])
        finally:
            process.terminate()
    check("同步後仍停權", denied(login, "cat") and not users("cat"))


def directory():
    rows = api("userdirectory.get", {"output": ["userdirectoryid", "name", "search_filter", "user_ref_attr",
                                                "group_filter"]}, admin)
    row, = [r for r in rows if r["name"] == "LDAP"]
    return row


def disabled(uid):
    row, = users("cat")
    return row["userid"] == uid and row["roleid"] == "0" and [g["name"] for g in row["usrgrps"]] == ["Disabled"]


def recipient(session):
    uid = users("cat")[0]["userid"]
    before, = users("example")
    web, untouched = Browser(), Browser()
    reserve = login("cat")
    key = token(admin, "example-recipient")
    check("收件人停權前各種存取有效", web.active() and untouched.active() and all(access(a) for a in (session, reserve, key)))
    operation = {"operationtype": "0", "esc_step_from": "1", "esc_step_to": "1",
                 "opmessage": {"default_msg": "1", "mediatypeid": "0"}, "opmessage_usr": [{"userid": uid}]}
    action, = api("action.create", {"name": "ExampleRecipient", "eventsource": "0", "status": "1",
                                    "filter": {"evaltype": "0", "conditions": []}, "operations": [operation]},
                  admin)["actionids"]
    revoke("suspend", "cat", rc=1)
    check("停權後 user.provision 使收件人只剩 Disabled", disabled(uid))
    check("action 收件人未刪除但已切斷網頁、API 與 token",
          not web.active() and denied(access, session) and denied(access, key))
    check("收件人仍在排除清單", "(uid=cat)" in directory()["search_filter"])
    revoke("restore", "cat", rc=1)
    check("刪除失敗不得恢復授權", disabled(uid) and "(uid=cat)" in directory()["search_filter"])
    api("userdirectory.update", {"userdirectoryid": directory()["userdirectoryid"],
                                 "user_ref_attr": "", "group_filter": "(memberUid=%{user})"}, admin)
    setup()
    config = directory()
    check("setup 更新目錄仍保留排除及登入名與 uid 雙重比對", "(uid=cat)" in config["search_filter"]
          and config["user_ref_attr"] == "uid" and config["group_filter"] == "(&(memberUid=%{user})(memberUid=%{ref}))")
    api("user.provision", [uid], admin)
    other, = users("example")
    api("user.provision", [other["userid"]], admin)
    other, = users("example")
    check("其他管理者仍在原群組", other == before and other["roleid"] == "3"
          and [g["name"] for g in other["usrgrps"]] == ["LDAP admins"])
    check("重跑 setup 與 provision 後收件人仍無權限", disabled(uid) and denied(login, "cat"))
    api("action.delete", [action], admin)
    revoke("suspend", "cat")
    check("移除 action 後重跑清除收件人", not users("cat"))
    revoke("restore", "cat")
    fresh = login("cat")
    check("重新授權後未用過的舊工作階段仍失效", access(fresh) and denied(access, reserve) and not untouched.active())
    return fresh


def ordinary(names):
    role = api("role.get", {"output": ["roleid"], "filter": {"name": "ApiUser"}}, admin)
    roleid = role[0]["roleid"] if role else api("role.create", {
        "name": "ApiUser", "type": "2", "rules": {"api.access": "1"}}, admin)["roleids"][0]
    group, = api("usergroup.get", {"output": ["usrgrpid"], "filter": {"name": "LDAP admins"}}, admin)
    api("userdirectory.update", {"userdirectoryid": directory()["userdirectoryid"],
                                 "provision_groups": [{"name": "example-admins", "roleid": roleid,
                                                       "user_groups": [{"usrgrpid": group["usrgrpid"]}]}]}, admin)
    api("user.provision", [users(name)[0]["userid"] for name in names], admin)


def collision():
    ordinary(["cat"])
    original, = users("cat")
    group, = api("usergroup.create", {"name": "ExampleInternal", "gui_access": "1"}, admin)["usrgrpids"]
    local, = api("user.create", {"username": "CAT", "passwd": "Example-Local-927!", "roleid": "1",
                                 "usrgrps": [{"usrgrpid": group}]}, admin)["userids"]
    before, = [row for row in users("cat") if row["userid"] == local]
    check("同名本機與 LDAP 帳號並存", before["userdirectoryid"] == "0"
          and original["userdirectoryid"] == directory()["userdirectoryid"] and len(users("cat")) == 2)
    revoke("suspend", "cat", rc=1)
    check("停權只留下原本的本機帳號", users("cat") == [before] and "(uid=cat)" in directory()["search_filter"])
    api("user.delete", [local], admin)
    api("usergroup.delete", [group], admin)
    revoke("restore", "cat")
    setup()
    check("重建 LDAP 帳號", access(login("cat")) and groups() == {"LDAP admins"})


def concurrent():
    names = ("example", "unseen")
    ordinary(names)
    barrier = threading.Barrier(2)

    def suspend(name):
        barrier.wait(timeout=10)
        return run_cli("suspend", name)

    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(suspend, names))
    check("至少一次並行停權成功", any(r.returncode == 0 for r in results))
    for name, result in zip(names, results):
        if result.returncode:
            check("只允許因鎖衝突重試", result.returncode == 1 and "--break-lock" in result.stdout)
            revoke("suspend", name)
    value = directory()["search_filter"]
    for name in names:
        check(f"並行停權後 {name} 已排除", f"(uid={name})" in value and not users(name) and denied(login, name))
        revoke("check", name)
    setup()
    check("並行停權後沒有殘鎖", not api("usergroup.get", {"filter": {"name": "zabbix-revoke lock"}}, admin))


def offline():
    global admin
    admin = login("Admin")
    row, = users("cat")
    check("停機測試前帳號仍有權限", groups() == {"LDAP admins"})
    revoke("remove", "cat", "--groups", "lab", rc=1)
    check("LDAP 停機時同步為 Disabled 仍保留帳號", disabled(row["userid"]))


def exact_login():
    global admin
    admin = login("Admin")
    check("登入前尚無帳號", not users("cat") and not users("ｃａｔ"))
    check("全形登入名搭配正確密碼仍遭拒", denied(login, "ｃａｔ", "pw-cat"))
    check("全形登入未建立帳號", not users("cat") and not users("ｃａｔ"))
    check("一般登入名可登入並取得原群組", access(login("cat")) and groups() == {"LDAP admins", "LDAP lab"})


def exercise():
    global admin
    admin = login("Admin")
    other = login("example")
    current, reserve = login("cat"), login("cat")
    web, untouched = Browser(), Browser()
    key, spare = token(current, "example-current"), token(current, "example-spare")
    check("停權前兩組工作階段、網頁和 token 都有效",
          all(access(a) for a in (current, reserve, key, spare)) and web.active() and untouched.active())
    delegated = token(current, "example-delegated", "Admin")
    check("代建給超級管理者的 token 有效", access(delegated))
    expected = {"LDAP admins", "LDAP lab"}
    check("LDAP 初始群組", groups() == expected)
    board, = api("dashboard.create", {"name": "ExampleBoard", "private": "1", "pages": [{}]}, current)["dashboardids"]
    chart, = api("map.create", {"name": "ExampleMap", "width": "100", "height": "100"}, current)["sysmapids"]
    operator = users("Admin")[0]["userid"]
    owner = users("cat")[0]["userid"]

    def owns(uid):
        for method, field, value in (("dashboard.get", "dashboardids", board), ("map.get", "sysmapids", chart)):
            rows = api(method, {field: [value], "output": ["userid"]}, admin)
            if len(rows) != 1 or rows[0]["userid"] != uid:
                return False
        return True

    check("停權前本人擁有儀表板和地圖", owns(owner))
    for args in (("suspend", "cat"), ("preview", "suspend", "cat")):
        result = run_cli(*args)
        check("超級管理者改用鎖定流程", result.returncode == 1 and "zabbix-lockdown.sh cat" in result.stdout
              and access(current) and web.active() and owns(owner) and not directory()["search_filter"])
    local_group, = api("usergroup.create", {"name": "ExtraLocal", "gui_access": "1"}, admin)["usrgrpids"]
    local_password = "Local-Example-987!"
    for name, role in (("LocalAdmin", "3"), ("LocalUser", "1")):
        api("user.create", {"username": name, "passwd": local_password, "roleid": role,
                            "usrgrps": [{"usrgrpid": local_group}]}, admin)
    local_session = login("LocalAdmin", local_password)
    second, = api("userdirectory.create", {"name": "Second", "idp_type": "1", "host": "ldaps://ldap.example.test",
                  "port": "636", "base_dn": "ou=people,dc=example,dc=com", "search_attribute": "uid"}, admin)["userdirectoryids"]
    linked, = api("usergroup.create", {"name": "SecondGroup", "gui_access": "2",
                                       "userdirectoryid": second}, admin)["usrgrpids"]
    old_admin = admin
    other_web = Browser("regular")
    check("鎖定前其他 LDAP 帳號的 API 與網頁工作階段有效", access(other) and other_web.active())
    print("lockdown", flush=True)
    check("鎖定流程完成", input() == "done")
    admin = login("Admin")
    check("清理後本機只留操作者可登入", denied(access, old_admin) and denied(access, local_session)
          and all(denied(login, name, local_password) for name in ("LocalAdmin", "LocalUser")))
    check("第二目錄與群組關聯已清除", len(api("userdirectory.get", {}, admin)) == 1
          and api("usergroup.get", {"usrgrpids": [linked], "output": ["userdirectoryid"]}, admin)[0]["userdirectoryid"] == "0")
    remaining, = api("token.get", {"output": ["name", "userid"]}, admin)
    check("只留佈建 token", remaining["name"] == "provision" and remaining["userid"] == users("zbx-provision")[0]["userid"])
    check("工作階段、網頁 cookie、token 失效", denied(access, current) and not web.active()
          and denied(access, key) and denied(access, delegated))
    check("其他 LDAP 帳號的舊 API 與網頁工作階段失效", denied(access, other) and not other_web.active())
    check("其他 LDAP 帳號可重新登入", access(login("example")) and Browser("regular").active())
    check("收到鎖定紀錄", any(b"action=lockdown target=cat " in line for line in MESSAGES))
    for name in ("cat", "CAT", " cat", "cat "):
        check(f"{name!r} 無法重新登入", denied(login, name))
    check("所有同名帳號已清除", not users("cat"))
    check("儀表板與地圖轉給操作者", owns(operator))
    sync()
    revoke("restore", "cat")
    current = login("cat")
    check("重新授權後依 LDAP 重建群組", access(current) and groups() == expected)
    check("停權期間未用過的工作階段、cookie、token 仍失效",
          denied(access, reserve) and not untouched.active() and denied(access, spare))
    ordinary(["cat"])
    current = recipient(current)
    revoke("remove", "cat", "--groups", "lab", rc=1)
    check("LDAP 尚未移除時保留工作階段", access(current) and groups() == expected)
    subprocess.run(["ldapmodify", "-x", "-H", "ldap://ldap", "-D", "cn=admin,dc=example,dc=com", "-w", "example-root"],
                   input="dn: cn=example-users,ou=group,dc=example,dc=com\nchangetype: modify\ndelete: memberUid\nmemberUid: cat\n",
                   text=True, check=True, timeout=30, stdout=subprocess.DEVNULL)
    revoke("remove", "cat", "--groups", "lab")
    check("部分移除清掉工作階段，重新登入只剩其他群組",
          denied(access, current) and access(login("cat")) and groups() == {"LDAP admins"})
    check("未登入者尚無帳號", not users("unseen"))
    revoke("suspend", "unseen")
    check("未登入者也能封鎖", denied(login, "unseen") and not users("unseen"))
    revoke("restore", "unseen")
    check("未登入者解除後能正常登入", access(login("unseen")))
    revoke("suspend", "Admin", rc=1)
    check("拒絕停權操作者", access(admin) and access(login("Admin")))
    collision()
    concurrent()
    check("收到撤權 syslog", any(b"zabbix-revoke: action=suspend target=cat " in line for line in MESSAGES))
    check("所有紀錄為 auth.notice，沒有 severity 0 到 3",
          all(line.startswith(b"<37>") and PASSWORD.read_bytes().strip() not in line for line in MESSAGES))


with socketserver.ThreadingTCPServer(("0.0.0.0", 514), Receiver) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    os.environ.update(SYSLOG_HOST="127.0.0.1", ZBX_PASSWORD_FILE=str(PASSWORD))
    try:
        if sys.argv[1:] == ["login"]:
            exact_login()
        elif sys.argv[1:] == ["offline"]:
            offline()
        else:
            exercise()
    except Exception as exc:
        print("FAIL -", str(exc).replace(PASSWORD.read_text().strip(), "***"))
        sys.exit(1)
    finally:
        server.shutdown()
