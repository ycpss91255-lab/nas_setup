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


def login(name):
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
    rows = api("user.get", {"output": ["userid", "username"], "selectUsrgrps": ["name"]}, admin)
    return [r for r in rows if r["username"].strip().casefold() == name.casefold()]


def groups():
    row, = users("cat")
    return {g["name"] for g in row["usrgrps"]}


def token(session, label):
    tokenid, = api("token.create", {"name": label, "userid": users("cat")[0]["userid"]}, session)["tokenids"]
    return api("token.generate", [tokenid], session)[0]["token"]


class Browser:
    def __init__(self):
        self.client = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
        self.client.open(WEB + "index.php", timeout=30).read()
        form = urllib.parse.urlencode(dict(name="cat", password="pw-cat", autologin="1", enter="Sign in"))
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


def revoke(*args, rc=0):
    result = subprocess.run([sys.executable, "/z/zabbix-revoke.py", "--yes", *args],
                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            text=True, timeout=120)
    if PASSWORD.read_text().strip() in result.stdout:
        raise AssertionError("輸出含管理者密碼")
    if result.returncode != rc:
        raise AssertionError(f"{args} 預期 rc {rc}，得到 {result.returncode}，{result.stdout[-500:]}")


def sync():
    env = dict(os.environ, ACCESS_FILE="/z/access", NODES_FILE="/z/nodes.yml", SECRETS_DIR="/z/secrets",
               LDAP_HOST="ldap.example.test", LDAP_BASE_DN="dc=example,dc=com", LDAP_BIND_USER="ldap-reader",
               TOKEN_FILE="/z/secrets/provision/token", PROVISION_INTERVAL="3600")
    result = subprocess.run([sys.executable, "/z/zabbix-setup.py"], env=env, capture_output=True, timeout=180)
    check("重新執行 setup 後仍停權", result.returncode == 0 and b"setup done" in result.stdout
          and denied(login, "cat") and not users("cat"))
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


def exercise():
    global admin
    admin = login("Admin")
    other = login("example")
    current, reserve = login("cat"), login("cat")
    web, untouched = Browser(), Browser()
    key, spare = token(current, "example-current"), token(current, "example-spare")
    check("停權前兩組工作階段、網頁和 token 都有效",
          all(access(a) for a in (current, reserve, key, spare)) and web.active() and untouched.active())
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
    started = time.monotonic()
    revoke("suspend", "cat")
    check("工作階段、網頁 cookie、token 失效", denied(access, current) and not web.active() and denied(access, key))
    print(f"ok   - 停權至確認失效耗時 {time.monotonic() - started:.3f} 秒")
    for name in ("cat", "CAT", " cat", "cat "):
        check(f"{name!r} 無法重新登入", denied(login, name))
    check("所有同名帳號已清除", not users("cat"))
    check("儀表板與地圖轉給操作者", owns(operator))
    for name, session in (("example", other), ("Admin", admin)):
        check(f"{name} 舊工作階段與重新登入正常", access(session) and access(login(name)))
    sync()
    revoke("restore", "cat")
    current = login("cat")
    check("重新授權後依 LDAP 重建群組", access(current) and groups() == expected)
    check("停權期間未用過的工作階段、cookie、token 仍失效",
          denied(access, reserve) and not untouched.active() and denied(access, spare))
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
    check("收到撤權 syslog", any(b"zabbix-revoke: action=suspend target=cat " in line for line in MESSAGES))
    check("所有紀錄為 auth.notice，沒有 severity 0 到 3",
          all(line.startswith(b"<37>") and PASSWORD.read_bytes().strip() not in line for line in MESSAGES))


with socketserver.ThreadingTCPServer(("127.0.0.1", 514), Receiver) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    os.environ.update(SYSLOG_HOST="127.0.0.1", ZBX_PASSWORD_FILE=str(PASSWORD))
    try:
        exercise()
    except Exception as exc:
        print("FAIL -", str(exc).replace(PASSWORD.read_text().strip(), "***"))
        sys.exit(1)
    finally:
        server.shutdown()
