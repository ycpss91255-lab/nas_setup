import argparse
import getpass
import http.client
import json
import os
import re
import socket
import sys
import time
import urllib.request
from pathlib import Path

ACCOUNT = r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}"
DEFAULT = "(%{attr}=%{user})"
PREFIX = "(&" + DEFAULT + "(!(|"
ENTRY = r"\(uid=(" + ACCOUNT + r")\)"
ACTIONS = ("suspend", "remove", "restore")


class Failure(Exception):
    def __init__(self, message, rc=1):
        super().__init__(message)
        self.rc = rc


class Parser(argparse.ArgumentParser):
    def error(self, message):
        self.print_usage(sys.stderr)
        self.exit(2, "參數錯誤，請用 --help 查看用法。密碼只能從終端機或檔案讀取。\n")


def arguments():
    parser = Parser(allow_abbrev=False)
    parser.add_argument("--url", default=os.getenv("ZBX_URL", "http://web:8080/api_jsonrpc.php"))
    parser.add_argument("--admin", default=os.getenv("ZBX_ADMIN", "Admin"))
    parser.add_argument("--password-file", default=os.getenv("ZBX_PASSWORD_FILE"))
    parser.add_argument("--yes", action="store_true")
    parser.add_argument("--no-syslog", action="store_true")
    commands = parser.add_subparsers(dest="command", required=True)
    parser.set_defaults(groups=None, revoke_created_tokens=False)
    for command in (*ACTIONS, "preview", "check"):
        sub = commands.add_parser(command, allow_abbrev=False)
        if command == "preview":
            sub.add_argument("action", choices=ACTIONS)
        else:
            sub.set_defaults(action=command)
        sub.add_argument("target", nargs="?" if command == "check" else None)
        if command in ("remove", "preview"):
            sub.add_argument("--groups")
        if command == "suspend":
            sub.add_argument("--revoke-created-tokens", action="store_true")
    args = parser.parse_args()
    if args.target is not None:
        if not re.fullmatch(ACCOUNT, args.target):
            raise Failure("帳號須以英數開頭，只能使用 ASCII 英數及 . _ -，最多 64 字元", 2)
        args.target = args.target.lower()
    if args.action == "remove":
        args.groups = [name.strip() for name in (args.groups or "").split(",")]
        if not all(args.groups):
            raise Failure("remove 需要 --groups 指定 access 名稱", 2)
    elif args.groups is not None:
        raise Failure("只有 remove 能指定 --groups", 2)
    if args.command in ACTIONS and not args.no_syslog and not os.getenv("SYSLOG_HOST"):
        raise Failure("請設定 SYSLOG_HOST 或指定 --no-syslog", 2)
    return args


def normalize(name):
    return name.strip().casefold()


def clean(value):
    return re.sub(r"[\x00-\x1f\x7f-\x9f\u2028\u2029]", " ", value)


class Audit:
    def __init__(self, args):
        self.host = None if args.no_syslog else os.getenv("SYSLOG_HOST")
        self.unsent = []
        self.fields = f"action={args.action} target={args.target} operator={clean(args.admin)}"

    def record(self, step, result="ok"):
        if not self.host:
            return
        now = time.localtime()
        month = "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split()[now.tm_mon - 1]
        stamp = f"{month} {now.tm_mday:2} {time.strftime('%H:%M:%S', now)}"
        header = f"<37>{stamp} zabbix zabbix-revoke: {self.fields}"
        tail = f" step={step} result={result}"
        line = header.encode()[:899 - len(tail.encode())].decode(errors="ignore") + tail
        try:
            with socket.create_connection((self.host, int(os.getenv("SYSLOG_PORT", "514"))), timeout=2) as conn:
                conn.sendall((line + "\n").encode())
        except (OSError, ValueError, OverflowError):
            if not self.unsent:
                print("警告：syslog 未送達，繼續執行")
            self.unsent.append(line)


class API:
    def __init__(self, url):
        self.url = url
        self.session = None

    def __call__(self, method, params):
        headers = {"Content-Type": "application/json-rpc"}
        if self.session:
            headers["Authorization"] = "Bearer " + self.session
        body = json.dumps(dict(jsonrpc="2.0", method=method, params=params, id=1)).encode()
        try:
            request = urllib.request.Request(self.url, body, headers)
            with urllib.request.urlopen(request, timeout=30) as response:
                data = json.load(response)
        except (OSError, ValueError, http.client.HTTPException):
            raise Failure(f"{method} 連線失敗或回應無法讀取") from None
        if not isinstance(data, dict) or "result" not in data or "error" in data:
            raise Failure(f"{method} API 拒絕請求")
        return data["result"]

    def directory(self):
        rows = self("userdirectory.get", {"output": ["userdirectoryid", "name", "idp_type", "search_filter"]})
        matches = [d for d in rows if d["name"] == "LDAP" and str(d["idp_type"]) == "1"]
        if len(matches) != 1:
            raise Failure("找不到唯一的 LDAP 目錄")
        directory = matches[0]
        value = directory["search_filter"]
        if value in ("", DEFAULT):
            names = []
        elif re.fullmatch(re.escape(PREFIX) + "(?:" + ENTRY + r")+\)\)\)", value):
            names = [name.lower() for name in re.findall(ENTRY, value)]
        else:
            raise Failure("LDAP search_filter 為自訂格式，拒絕覆寫")
        return directory["userdirectoryid"], value, names

    def users(self):
        rows = self("user.get", {"output": ["userid", "username", "userdirectoryid"],
                                 "selectUsrgrps": ["name"], "selectRole": ["type"]})
        return {u["userid"]: u for u in rows}

    def tokens(self):
        return self("token.get", {"output": ["tokenid", "name", "userid", "creator_userid"]})


def targets(users, name):
    return [uid for uid, u in users.items() if normalize(u["username"]) == name]


def group_names(user):
    return [g["name"] for g in user["usrgrps"]]


def check(api, name):
    excluded = api.directory()[2]
    if name is None:
        print("停權清單：", "、".join(excluded) or "無")
        return 0
    users = api.users()
    ids = targets(users, name)
    print(name, "排除中" if name in excluded else "沒有排除")
    print("Zabbix 帳號：", "存在" if ids else "不存在")
    for uid in ids:
        user = users[uid]
        print(repr(user["username"]), "群組：", "、".join(group_names(user)) or "無")
    print("token 數：", sum(t["userid"] in ids for t in api.tokens()))
    return 0 if name in excluded and not ids else 3


class Operation:
    def __init__(self, api, args):
        self.api = api
        self.args = args
        self.name = args.target
        self.action = args.action
        self.status = "尚未修改"
        self.completed = []
        self.number = 1
        self.step = "預查"
        self.round = 1

    def preflight(self):
        self.did, self.original, self.excluded = self.api.directory()
        self.status = "排除中" if self.name in self.excluded else "未排除"
        self.groups = {g["name"]: g for g in self.api("usergroup.get", {
            "output": ["name", "users_status", "gui_access"]})}
        self.users = self.api.users()
        operators = [uid for uid, u in self.users.items() if u["username"] == self.args.admin]
        if not operators:
            operators = targets(self.users, normalize(self.args.admin))
        if len(operators) != 1:
            raise Failure("無法辨識操作者")
        self.operator = operators[0]
        self.identify()
        names = self.excluded.copy()
        if self.action == "remove":
            self.requested = {"LDAP " + name for name in self.args.groups}
            missing = self.requested.difference(self.groups)
            if missing:
                raise Failure("找不到群組：" + "、".join(sorted(missing)), 2)
            if not self.ids or self.name in names:
                raise Failure("帳號不存在或正在停權，不能部分移除")
        elif self.action == "restore":
            if self.name not in names:
                raise Failure("帳號不在停權清單")
            names = [n for n in names if n != self.name]
        elif self.name not in names:
            names.append(self.name)
        self.new_filter = PREFIX + "".join(f"(uid={n})" for n in names) + ")))" if names else ""
        if len(self.new_filter) > 255:
            raise Failure("排除條件超過 255 字元，請先在 LDAP 處理完其他人，再用 restore 釋出空間")
        self.inventory()
        self.steps = [("刪除 token", self.delete_tokens), ("轉移儀表板與地圖", self.transfer),
                      ("刪除帳號與工作階段", self.delete_users)]
        if self.action == "suspend":
            self.steps.insert(0, ("加入並確認 LDAP 排除清單", self.update))
            self.steps.append(("驗證排除與帳號清除", self.verify_suspend))
        elif self.action == "remove":
            self.steps.insert(0, ("同步 LDAP 並驗證移除 " + "、".join(sorted(self.requested)), self.provision))
        else:
            self.steps.extend([("驗證殘留帳號已清除", self.verify_empty),
                               ("解除 LDAP 排除", self.update), ("驗證解除排除", self.verify_filter)])

    def enabled_admin(self, user):
        if normalize(user["username"]) == "guest" or str((user["role"] or {}).get("type")) != "3":
            return False
        groups = [self.groups[name] for name in group_names(user)]
        return bool(groups) and all(str(g["users_status"]) == "0" and str(g["gui_access"]) != "3"
                                    for g in groups)

    def identify(self):
        self.ids = targets(self.users, self.name)
        if self.name in ("guest", "zbx-provision", normalize(self.args.admin)) or self.operator in self.ids:
            raise Failure("拒絕處理操作者、guest 或佈建帳號")
        if any(self.users[uid]["userdirectoryid"] == "0" for uid in self.ids):
            raise Failure("有同名本機帳號，拒絕處理")
        admins = [u for uid, u in self.users.items() if uid not in self.ids and self.enabled_admin(u)
                  and (u["userdirectoryid"] == "0" or normalize(u["username"]) not in self.excluded)]
        if not admins:
            raise Failure("會鎖死所有管理者")
        print("剩餘可用管理者：", len(admins))
        if all(u["userdirectoryid"] == "0" for u in admins):
            print("警告：只剩本機管理者")

    def inventory(self):
        print(f"{self.action} {self.name}，目前{self.status}")
        print("受影響的 Zabbix 帳號：", "、".join(repr(self.users[i]["username"]) for i in self.ids) or "無")
        self.tokenids = []
        for token in self.api.tokens():
            owner = token["userid"]
            own = owner in self.ids
            if not own and token["creator_userid"] not in self.ids:
                continue
            username = self.users[owner]["username"]
            delete = (own or self.args.revoke_created_tokens) and normalize(username) != "zbx-provision"
            if delete:
                self.tokenids.append(token["tokenid"])
            print("刪除" if delete else "警告：保留", "本人" if own else "代建",
                  "token", repr(token["name"]), "擁有者", repr(username))
        self.objects = []
        for table, key, label in (("dashboard", "dashboardid", "儀表板"), ("map", "sysmapid", "地圖")):
            rows = self.api(table + ".get", {"output": [key, "name", "userid"]})
            for row in rows:
                if row["userid"] in self.ids:
                    print("轉移", label, repr(row["name"]), "給", repr(self.args.admin))
                    self.objects.append((table + ".update", {key: row[key], "userid": self.operator}))
        if self.ids:
            print("刪除帳號會遺失個人設定（如語言偏好）、本人 token，並終止網頁與 API 工作階段。")

    def update(self):
        if self.api.directory()[:2] != (self.did, self.original):
            raise Failure("預覽後 LDAP 設定已變動，停止覆寫")
        if self.new_filter != self.original:
            self.status = "排除變更待確認"
            self.api("userdirectory.update", {"userdirectoryid": self.did, "search_filter": self.new_filter})
        if self.action == "suspend":
            self.verify_filter()

    def verify_filter(self):
        if self.api.directory()[:2] != (self.did, self.new_filter):
            self.status = "排除設定與預期不符"
            raise Failure(self.status)
        self.status = "排除中" if self.action == "suspend" else "已解除排除"

    def provision(self):
        self.api("user.provision", self.ids)
        users = self.api.users()
        if set(targets(users, self.name)) != set(self.ids):
            raise Failure("同步期間帳號變動")
        for uid in self.ids:
            names = set(group_names(users[uid]))
            remaining = self.requested.intersection(names)
            if remaining:
                raise Failure("仍在 " + "、".join(sorted(remaining)) + "，請先去 LDAP 移除或改用 suspend")
            if not names or names == {"Disabled"}:
                print("警告：可能 LDAP 群組全移除或 LDAP 連不上，仍會清除帳號")

    def delete_tokens(self):
        if self.tokenids:
            self.api("token.delete", self.tokenids)

    def transfer(self):
        for method, params in self.objects:
            self.api(method, params)

    def delete_users(self):
        if self.ids:
            self.api("user.delete", self.ids)

    def verify_empty(self):
        if targets(self.api.users(), self.name):
            raise Failure("仍有殘留帳號，保留排除")

    def verify_suspend(self):
        self.verify_filter()
        self.users = self.api.users()
        if not targets(self.users, self.name):
            return
        if self.round >= 3:
            raise Failure("三輪後仍有同名帳號")
        self.round += 1
        print(f"\n發現同名帳號，開始第 {self.round} 輪清理")
        self.identify()
        self.inventory()
        return "repeat"

    def confirm(self):
        print("預覽步驟：", " → ".join(label for label, _ in self.steps))
        if self.args.command == "preview" or self.args.yes:
            return
        if not sys.stdin.isatty():
            raise Failure("非互動執行須指定 --yes", 2)
        if input(f"請輸入帳號 {self.name} 確認：").lower() != self.name:
            raise Failure("帳號不符，已取消")

    def report_failure(self, reason):
        done = "、".join(self.completed) or "無"
        print(f"停在第 {self.number} 步：{self.step}（{reason}）；已完成：{done}；"
              f"目前狀態：{self.status}；排除問題後重跑同一個指令即可")

    def run(self, audit):
        index = 0
        while index < len(self.steps):
            self.step, execute = self.steps[index]
            self.number = index + 1
            progress = f"[{self.number}/{len(self.steps)}] {self.step} ... "
            log_step = f"{self.round}.{self.number}" if self.round > 1 else str(self.number)
            try:
                result = execute()
            except (Exception, KeyboardInterrupt):
                print(progress + "failed", flush=True)
                audit.record(log_step, "failed")
                raise
            print(progress + ("需再次清理" if result == "repeat" else "ok"), flush=True)
            audit.record(log_step)
            if result != "repeat":
                self.completed.append(self.step)
            index = 1 if result == "repeat" else index + 1
        if self.action == "restore":
            print("權限等於 LDAP 當下的內容，本人下次登入時重建。個人設定與 token 不會回來。")
        elif self.action == "remove":
            print("下次登入時依 LDAP 重建剩餘權限。")


def main():
    args = arguments()
    api = API(args.url)
    op = Operation(api, args)
    audit = Audit(args)
    started = False
    rc = 1
    try:
        op.step = "讀取密碼與登入"
        if args.password_file:
            password = Path(args.password_file).read_text().rstrip("\r\n")
        else:
            password = getpass.getpass("Zabbix 管理者密碼：")
        api.session = api("user.login", {"username": args.admin, "password": password})
        op.step = "預查"
        if args.command == "check":
            rc = check(api, args.target)
        else:
            op.preflight()
            op.confirm()
            if args.command != "preview":
                started = True
                audit.record("start")
                op.run(audit)
            rc = 0
    except (Exception, KeyboardInterrupt) as exc:
        rc = exc.rc if isinstance(exc, Failure) else 1
        reason = str(exc) if isinstance(exc, Failure) else "請檢查輸入、密碼檔或 API 回應"
        op.report_failure(reason)
    finally:
        if api.session:
            try:
                api("user.logout", [])
            except Failure as exc:
                op.step = "登出"
                op.number += 1
                op.report_failure(exc)
                rc = 1
        if started:
            audit.record("end", "ok" if rc == 0 else "failed")
            for line in audit.unsent:
                print(line)
    return 4 if rc == 0 and audit.unsent else rc


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Failure as error:
        print(error, file=sys.stderr)
        sys.exit(error.rc)
