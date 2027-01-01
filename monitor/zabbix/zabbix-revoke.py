import argparse
import getpass
import http.client
import json
import os
import re
import secrets
import socket
import sys
import time
import urllib.request
from contextlib import contextmanager
from pathlib import Path

ACCOUNT = r"[A-Za-z0-9_][A-Za-z0-9._-]{0,63}"
LOCK = "zabbix-revoke lock"
LOCK_HINT = "請先用 check 確認是否留下鎖，確認沒有人在執行後，再加全域選項 --break-lock 重跑"
DEFAULT = "(%{attr}=%{user})"
PREFIX = "(&" + DEFAULT + "(!(|"
ENTRY = r"\(uid=(" + ACCOUNT + r")\)"
ACTIONS = ("suspend", "remove", "restore")
SERVICE = "zbx-provision"
TOKEN = "provision"
AUTH = ("http_auth_enabled", "saml_auth_enabled", "saml_jit_status")
REFS = dict(user_ref_attr="uid", group_filter="(&(memberUid=%{user})(memberUid=%{ref}))")


class Failure(Exception):
    def __init__(self, message, rc=1):
        super().__init__(message)
        self.rc = rc


class Rejected(Failure):
    pass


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
    parser.add_argument("--break-lock", action="store_true")
    commands = parser.add_subparsers(dest="command", required=True)
    parser.set_defaults(groups=None, revoke_created_tokens=False)
    for command in (*ACTIONS, "lockdown", "preview", "check"):
        sub = commands.add_parser(command, allow_abbrev=False)
        if command == "preview":
            sub.add_argument("action", choices=ACTIONS)
        else:
            sub.set_defaults(action=command)
        if command == "lockdown":
            sub.add_argument("phase", choices=("prepare", "clean", "verify"))
        sub.add_argument("target", nargs="?" if command == "check" else None)
        if command in ("remove", "preview"):
            sub.add_argument("--groups")
        if command in ("suspend", "preview"):
            sub.add_argument("--revoke-created-tokens", action="store_true")
    args = parser.parse_args()
    if args.target is not None:
        if not re.fullmatch(ACCOUNT, args.target):
            raise Failure("帳號須以英數或底線開頭，只能使用 ASCII 英數及 . _ -，最多 64 字元", 2)
        args.target = args.target.lower()
    if args.revoke_created_tokens and args.action != "suspend":
        raise Failure("只有 suspend 能指定 --revoke-created-tokens", 2)
    if args.action == "remove":
        args.groups = (args.groups or "").split(",")
        if not all(re.fullmatch(r"[A-Za-z0-9_.-]+", name) for name in args.groups):
            raise Failure("remove 需要 --groups 指定 access 名稱", 2)
    elif args.groups is not None:
        raise Failure("只有 remove 能指定 --groups", 2)
    if args.command == "lockdown" and os.getenv("ZBX_ENTRY_CLOSED") != "1":
        raise Failure("請在 NAS 執行 zabbix-lockdown.sh 關閉入口")
    if args.command == "lockdown" and not args.password_file:
        raise Failure("lockdown 需要密碼檔", 2)
    if args.command in (*ACTIONS, "lockdown") and not args.no_syslog and not os.getenv("SYSLOG_HOST"):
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
        if args.action == "remove":
            self.fields += " groups=" + ",".join(args.groups)
        elif args.action == "suspend":
            self.fields += " created_tokens=" + ("revoke" if args.revoke_created_tokens else "keep")

    def record(self, step, result="ok"):
        now = time.localtime()
        month = "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split()[now.tm_mon - 1]
        stamp = f"{month} {now.tm_mday:2} {time.strftime('%H:%M:%S', now)}"
        header = f"<37>{stamp} zabbix zabbix-revoke: {self.fields}"
        tail = f" step={step} result={result}"
        line = header.encode()[:899 - len(tail.encode())].decode(errors="ignore") + tail
        if not self.host:
            self.unsent.append(line)
            return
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
            if method == "user.login":
                raise Failure("登入失敗") from None
            raise Failure(f"{method} 連線失敗或回應無法讀取") from None
        if not isinstance(data, dict) or "result" not in data or "error" in data:
            if method == "user.login":
                raise Failure("登入失敗")
            error = data.get("error") if isinstance(data, dict) else None
            if not isinstance(error, dict):
                raise Failure(f"{method} 回應格式錯誤")
            reason = clean(str(error.get("data", "")))[:300]
            raise Rejected(f"{method} API 拒絕請求 {reason}")
        return data["result"]

    def directory(self):
        rows = self("userdirectory.get", {"output": ["userdirectoryid", "name", "idp_type", "search_filter"]})
        directory = ldap_directory(rows)
        value = directory["search_filter"]
        return directory["userdirectoryid"], value, exclusions(value)

    def users(self):
        rows = self("user.get", {"output": ["userid", "username", "userdirectoryid"],
                                 "selectUsrgrps": ["name"], "selectRole": ["type", "name"]})
        return {u["userid"]: u for u in rows}

    def groups(self, warn=False):
        groups = {g["name"]: g for g in self("usergroup.get", {
            "output": ["usrgrpid", "name", "users_status", "gui_access", "userdirectoryid"]})}
        if warn and LOCK in groups:
            print("警告：目前有執行鎖，資料可能正在變動")
        return groups

    @contextmanager
    def lock(self, old):
        if old:
            ids = [old["usrgrpid"]]
            group, = self("usergroup.get", {
                "usrgrpids": ids, "output": [], "selectUsers": ["userid"],
                "selectHostGroupRights": ["id"], "selectTemplateGroupRights": ["id"],
                "selectTagFilters": ["groupid"]})
            try:
                if any(group[k] for k in ("users", "hostgroup_rights", "templategroup_rights", "tag_filters")):
                    raise Failure("同名群組有成員、權限或標籤過濾")
                self("usergroup.delete", ids)
            except Failure as exc:
                print(f"警告：{exc}，不持鎖繼續執行")
                yield
                return
        try:
            ids = self("usergroup.create", {"name": LOCK})["usrgrpids"]
        except Failure as exc:
            raise Failure(f"無法取得鎖，可能有人正在執行。{LOCK_HINT}（{exc}）") from None
        try:
            yield
        finally:
            try:
                self("usergroup.delete", ids)
            except Failure as exc:
                print(f"警告：釋放鎖失敗，{LOCK_HINT}（{exc}）")

    def tokens(self):
        return self("token.get", {"output": ["tokenid", "name", "userid", "creator_userid"]})


def ldap_directory(rows):
    matches = [d for d in rows if d["name"] == "LDAP" and str(d["idp_type"]) == "1"]
    if len(matches) != 1:
        raise Failure("找不到唯一的 LDAP 目錄")
    return matches[0]


def exclusions(value):
    if value in ("", DEFAULT):
        names = []
    elif re.fullmatch(re.escape(PREFIX) + "(?:" + ENTRY + r")+\)\)\)", value):
        names = [name.lower() for name in re.findall(ENTRY, value)]
    else:
        raise Failure("LDAP search_filter 為自訂格式，拒絕覆寫")
    return names


def search_filter(names):
    value = PREFIX + "".join(f"(uid={n})" for n in names) + ")))" if names else ""
    if len(value) > 255:
        raise Failure("排除條件超過 255 字元，請先在 LDAP 處理完其他人，再用 restore 釋出空間")
    return value


def targets(users, name):
    return [uid for uid, u in users.items() if normalize(u["username"]) == name]


def group_names(user):
    return [g["name"] for g in user["usrgrps"]]


def super_admin(user):
    return str((user.get("role") or {}).get("type")) == "3"


def check(api, name):
    api.groups(warn=True)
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
        self.cutoff_confirmed = False
        self.hint = "排除問題後重跑同一個指令即可"

    def check_target(self):
        if self.name in ("admin", "guest", "zbx-provision", normalize(self.args.admin)):
            raise Failure("拒絕處理 Admin、guest、佈建帳號或操作者")

    def preflight(self, locked=False):
        self.check_target()
        self.users = self.api.users()
        if self.action == "suspend" and any(super_admin(self.users[i]) for i in targets(self.users, self.name)):
            raise Failure(f"對象是超級管理者，請改在 NAS 執行 zabbix-lockdown.sh {self.name}")
        self.did, self.original, self.excluded = self.api.directory()
        self.status = "排除中" if self.name in self.excluded else "未排除"
        self.groups = self.api.groups(warn=self.args.command == "preview")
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
            if not self.ids:
                print("此目錄沒有帳號與工作階段要清除，下次登入依 LDAP 授權。")
                return False
            if self.name in names:
                raise Failure("正在停權，不能部分移除")
            for group in sorted(self.requested):
                if not any(group in group_names(self.users[i]) for i in self.ids):
                    print("原本就不在", group)
        elif self.action == "restore":
            if self.name not in names:
                print("本來就沒有停權。")
                return False
            names = [n for n in names if n != self.name]
        elif self.name not in names:
            names.append(self.name)
        self.check_admins()
        self.new_filter = search_filter(names)
        self.inventory(show=not locked)
        if self.action == "remove":
            self.steps = [("同步 LDAP 並驗證移除 " + "、".join(sorted(self.requested)), self.provision)]
        else:
            self.steps = [("設定並確認 LDAP 排除清單", self.exclude), ("切斷存取", self.cutoff)]
        self.steps.extend([("重新清點 token、儀表板與地圖", self.inventory),
                           ("刪除 token", self.delete_tokens), ("轉移儀表板與地圖", self.transfer),
                           ("刪除帳號與工作階段", self.delete_users),
                           ("驗證清除結果", self.verify)])
        if self.action == "restore":
            self.steps.append(("解除 LDAP 排除並驗證", self.restore))
        return True

    def enabled_admin(self, user):
        if normalize(user["username"]) == "guest" or not super_admin(user):
            return False
        groups = [self.groups[name] for name in group_names(user)]
        if not groups or any(str(g["users_status"]) != "0" for g in groups):
            return False
        access = max(int(g["gui_access"]) for g in groups) or self.default_access
        return access == (1 if user["userdirectoryid"] == "0" else 2)

    def matching(self, users):
        return [i for i in targets(users, self.name) if users[i]["userdirectoryid"] == self.did]

    def identify(self):
        self.ids = self.matching(self.users)
        self.others = set(targets(self.users, self.name)).difference(self.ids)
        for uid in sorted(self.others):
            user = self.users[uid]
            print("警告：需要人工確認同名帳號", repr(user["username"]),
                  "超級管理者" if super_admin(user) else "非超級管理者")

    def check_admins(self):
        auth = self.api("authentication.get", {"output": ["authentication_type"]})
        self.default_access = int(auth["authentication_type"]) + 1
        admins = [u for uid, u in self.users.items() if uid not in self.ids and self.enabled_admin(u)
                  and (u["userdirectoryid"] != self.did or normalize(u["username"]) not in self.excluded)]
        if not admins:
            raise Failure("會鎖死所有管理者")
        print("剩餘可用管理者：", len(admins), "、".join(repr(u["username"]) for u in admins))
        print("若有不認得的管理者，請立即查明並處理。")
        if all(u["userdirectoryid"] == "0" for u in admins):
            print("警告：只剩本機管理者")

    def inventory(self, show=True):
        if show:
            print(f"{self.action} {self.name}，目前{self.status}")
            print("受影響的 Zabbix 帳號：", "、".join(repr(self.users[i]["username"]) for i in self.ids) or "無")
        self.revoke = {}
        for token in self.api.tokens():
            owner = token["userid"]
            own = owner in self.ids
            if not own and token["creator_userid"] not in self.ids:
                continue
            username = self.users[owner]["username"]
            service = normalize(username) == "zbx-provision"
            delete = not service and (own or self.args.revoke_created_tokens or super_admin(self.users[owner]))
            if delete:
                self.revoke[token["tokenid"]] = token
            if show:
                print("刪除" if delete else "警告：保留", "本人" if own else "代建",
                      "token", repr(token["name"]), "擁有者", repr(username), "請另行輪替" if service else "")
        self.objects = []
        for table, key, label in (("dashboard", "dashboardid", "儀表板"), ("map", "sysmapid", "地圖")):
            rows = self.api(table + ".get", {"output": [key, "name", "userid"]})
            for row in rows:
                if row["userid"] in self.ids:
                    if show:
                        print("轉移", label, repr(row["name"]), "給", repr(self.args.admin))
                    self.objects.append((table + ".update", {key: row[key], "userid": self.operator}))
        if show and self.ids:
            print("刪除帳號會遺失個人設定（如語言偏好）、本人 token，並終止網頁與 API 工作階段。")

    def update(self, value, status, **fields):
        if self.api.directory()[:2] != (self.did, self.original):
            raise Failure("預查後 LDAP 設定已變動，停止覆寫")
        self.status = "排除變更待確認"
        self.api("userdirectory.update", dict(fields, userdirectoryid=self.did, search_filter=value))
        self.verify_filter(value)
        self.status = status

    def verify_filter(self, value):
        if self.api.directory()[:2] != (self.did, value):
            self.status = "排除設定與預期不符"
            raise Failure(self.status)

    def exclude(self):
        value = self.original if self.action == "restore" else self.new_filter
        self.update(value, "排除中", **REFS)

    def restore(self):
        self.update(self.new_filter, "已解除排除")

    def provision(self):
        self.api("user.provision", self.ids)
        self.users = self.api.users()
        if set(self.matching(self.users)) != set(self.ids):
            raise Failure("同步期間帳號變動")
        groups = [set(group_names(self.users[i])) for i in self.ids]
        if any(not names or names == {"Disabled"} for names in groups):
            raise Failure("可能 LDAP 連不上或群組已全移除，請確認 LDAP 後重跑，全面停權請用 suspend")
        remaining = self.requested.intersection(set().union(*groups))
        if remaining:
            raise Failure("仍在 " + "、".join(sorted(remaining)) + "，請先去 LDAP 移除或改用 suspend")

    def disabled(self):
        return bool(self.ids) and all(group_names(self.users[i]) == ["Disabled"] for i in self.ids)

    def cutoff(self):
        self.cutoff_confirmed = False
        if not self.ids:
            return
        try:
            self.api("user.provision", self.ids)
        except Failure as exc:
            print("警告：同步失敗，繼續清除", exc)
        try:
            self.users = self.api.users()
            self.identify()
            if not self.disabled():
                print("警告：無法確認所有變體是否只剩 Disabled，繼續清除")
                return "warning"
            self.cutoff_confirmed = True
        except Failure as exc:
            print("警告：無法確認是否切斷存取，繼續清除", exc)
            return "warning"

    def delete_tokens(self):
        if self.revoke:
            self.api("token.delete", list(self.revoke))

    def warn_tokens(self):
        pending = {i for i, t in self.revoke.items() if t["userid"] not in self.ids}
        if not pending:
            return
        try:
            pending.intersection_update(t["tokenid"] for t in self.api.tokens())
        except Failure as exc:
            print("警告：無法確認 token 是否已刪除", exc)
        if pending:
            self.hint = "請人工核對並刪除代建 token，刪帳號後重跑無法追查建立者"
            for i in sorted(pending):
                print("待人工刪除的代建 token", repr(self.revoke[i]["name"]), "ID", i)

    def transfer(self):
        errors = []
        for method, params in self.objects:
            try:
                self.api(method, params)
            except Failure as exc:
                errors.append(str(exc))
        if errors:
            raise Failure("、".join(errors))

    def delete_users(self):
        if not self.ids:
            return
        try:
            self.api("user.delete", self.ids)
        except Failure as exc:
            try:
                self.users = self.api.users()
                self.identify()
                state = "存取已切斷" if self.disabled() else "未能確認切斷存取，請檢查殘留帳號"
            except Failure as read_error:
                state = f"無法確認是否切斷存取（{read_error}）"
            raise Failure(f"{exc}。{state}，請移除動作、排程報表等引用") from None

    def verify(self):
        if self.action == "suspend":
            self.verify_filter(self.new_filter)
        self.users = self.api.users()
        self.identify()
        if not self.ids:
            if self.action == "suspend" and self.others:
                raise Failure("已完成 LDAP 停權，其他同名帳號需要人工確認")
            return
        if self.action != "suspend":
            raise Failure("仍有殘留帳號")
        if self.round >= 3:
            raise Failure("三輪後仍有同名帳號")
        self.round += 1
        print(f"\n發現同名帳號，開始第 {self.round} 輪清理")
        self.check_admins()
        return "repeat"

    def confirm(self):
        print("預覽步驟：", " → ".join(label for label, _ in self.steps))
        if self.args.command == "preview" or self.args.yes:
            return
        if not sys.stdin.isatty():
            raise Failure("非互動執行須指定 --yes", 2)
        try:
            answer = input(f"請輸入帳號 {self.name} 確認：")
        except KeyboardInterrupt:
            raise Failure("已取消") from None
        if answer.lower() != self.name:
            raise Failure("帳號不符，已取消")

    def report_failure(self, reason):
        done = "、".join(self.completed) or "無"
        print(f"停在第 {self.number} 步：{self.step}（{reason}）；已完成：{done}；"
              f"目前狀態：{self.status}；{self.hint}")

    def run(self, audit):
        errors = []
        index = 0
        while index < len(self.steps):
            self.step, execute = self.steps[index]
            self.number = index + 1
            progress = f"[{self.number}/{len(self.steps)}] {self.step} ... "
            log_step = f"{self.round}.{self.number}" if self.round > 1 else str(self.number)
            try:
                result = execute()
            except (Exception, KeyboardInterrupt) as exc:
                print(progress + "failed", flush=True)
                audit.record(log_step, "failed")
                if not isinstance(exc, Failure) or execute not in (self.delete_tokens, self.transfer):
                    raise
                if execute == self.delete_tokens:
                    if self.cutoff_confirmed:
                        raise
                    self.warn_tokens()
                print(exc)
                errors.append(self.step)
                index += 1
                continue
            print(progress + ("需再次清理" if result == "repeat" else result or "ok"), flush=True)
            audit.record(log_step, "warning" if result == "warning" else "ok")
            if not result:
                self.completed.append(self.step)
            if execute == self.verify and not result and errors:
                raise Failure("清除時發生錯誤：" + "、".join(errors))
            index = 1 if result == "repeat" else index + 1
        if self.action == "restore":
            print("權限等於 LDAP 當下的內容，本人下次登入時重建。個人設定與 token 不會回來。")
        elif self.action == "remove":
            print("下次登入時依 LDAP 重建剩餘權限。")


class Lockdown(Operation):
    def run(self, audit, password):
        self.audit = audit
        self.password = password
        login = self.api("user.login", dict(username=self.args.admin, password=password, userData=True))
        self.api.session = login["sessionid"]
        self.step = "預查"
        self.operator = login["userid"]
        self.users = self.api.users()
        operator = self.users[self.operator]
        if operator["userdirectoryid"] != "0" or not super_admin(operator):
            raise Failure("操作者必須是本機超級管理者")
        self.check_target()
        self.groups = self.api.groups()
        getattr(self, self.args.phase)()

    def report_failure(self, reason):
        print(f"lockdown {self.args.phase} 停在 {self.step}（{reason}）")

    @contextmanager
    def stage(self, label):
        self.step = label
        key = f"{self.args.phase}.{self.number}"
        print(key, label, flush=True)
        self.result = "ok"
        try:
            yield
        except (Exception, KeyboardInterrupt):
            self.audit.record(key, "failed")
            raise
        self.audit.record(key, self.result)
        self.number += 1

    def prepare(self):
        with self.stage("撤銷全部 token"):
            tokens = self.api.tokens()
            for t in tokens:
                print("刪除 token", repr(t["name"]), repr(self.users[t["userid"]]["username"]))
            if tokens:
                self.api("token.delete", [t["tokenid"] for t in tokens])
        with self.stage("關閉額外驗證"):
            auth = self.api("authentication.get", {})
            changes = {k: "0" for k in AUTH if int(auth.get(k, 0))}
            if changes:
                print("關閉", *changes)
                self.api("authentication.update", changes)
        with self.stage("設定 Disabled"):
            group = self.groups.get("Disabled")
            if not group:
                self.api("usergroup.create", dict(name="Disabled", users_status="1"))
            elif int(group["users_status"]) != 1:
                self.api("usergroup.update", dict(usrgrpid=group["usrgrpid"], users_status="1"))

    def directories(self):
        return self.api("userdirectory.get", {"output": ["userdirectoryid", "name", "idp_type", "search_filter", *REFS]})

    def service(self):
        return next((i for i, u in self.users.items() if u["username"] == SERVICE and u["userdirectoryid"] == "0"), None)

    def clean(self):
        with self.stage("設定 LDAP 排除"):
            rows = self.directories()
            ldap = ldap_directory(rows)
            did = ldap["userdirectoryid"]
            others = [d["userdirectoryid"] for d in rows if d != ldap]
            try:
                names = exclusions(ldap["search_filter"])
            except Failure:
                print("無法解析，原 search_filter", repr(ldap["search_filter"]))
                names = []
            if self.name not in names:
                names.append(self.name)
            fields = dict(REFS, search_filter=search_filter(names), userdirectoryid=did)
            if not fields.items() <= ldap.items():
                self.api("userdirectory.update", fields)
            if not fields.items() <= ldap_directory(self.directories()).items():
                raise Failure("LDAP 排除或群組設定與預期不符")
        with self.stage("停用其他本機帳號"):
            service = self.service()
            if not service:
                raise Failure("找不到本機 zbx-provision")
            roles = {r["name"]: r["roleid"] for r in self.api("role.get", {"output": ["roleid", "name"]})}
            for uid, u in self.users.items():
                if u["userdirectoryid"] != "0" or uid in (service, self.operator):
                    continue
                guest = u["username"] == "guest"
                role = "Guest role" if guest else "User role"
                groups = [g for g in ("Guests", "Disabled") if g in self.groups and (guest or g == "Disabled")]
                old = (u.get("role") or {}).get("name")
                if old == role and set(group_names(u)) == set(groups):
                    continue
                print("停用", repr(u["username"]), "原角色", repr(old), "原群組", group_names(u), flush=True)
                self.api("user.update", dict(userid=uid, roleid=roles[role],
                         usrgrps=[dict(usrgrpid=self.groups[g]["usrgrpid"]) for g in groups]))
        with self.stage("終止服務帳號工作階段"):
            self.api("user.update", dict(userid=service, passwd=secrets.token_urlsafe(32)))
        with self.stage("轉移物件與清除帳號"):
            ldap_ids = [i for i, u in self.users.items() if u["userdirectoryid"] == did]
            blocked = [i for i in targets(self.users, self.name) if i in ldap_ids]
            foreign = [i for i, u in self.users.items() if u["userdirectoryid"] in others]
            for table, key in (("dashboard", "dashboardid"), ("map", "sysmapid")):
                for row in self.api(table + ".get", {"output": [key, "userid"]}):
                    if row["userid"] in blocked or row["userid"] in foreign:
                        self.api(table + ".update", {key: row[key], "userid": self.operator})
            if blocked:
                self.api("user.provision", blocked)
            for uid in blocked:
                try:
                    self.api("user.delete", [uid])
                    ldap_ids.remove(uid)
                except Rejected as exc:
                    user = self.api.users().get(uid)
                    if not user or user["userdirectoryid"] != did or group_names(user) != ["Disabled"]:
                        raise
                    print("警告：", repr(user["username"]), "只剩 Disabled", exc)
                    self.result = "warning"
            if foreign:
                self.api("user.delete", foreign)
        with self.stage("解除群組關聯並刪除其他目錄"):
            for g in self.groups.values():
                if g.get("userdirectoryid") in others:
                    self.api("usergroup.update", dict(usrgrpid=g["usrgrpid"], userdirectoryid="0"))
            if others:
                self.api("userdirectory.delete", others)
        with self.stage("同步 LDAP 帳號"):
            if ldap_ids:
                self.api("user.provision", ldap_ids)
        with self.stage("終止操作者工作階段並重新登入"):
            self.api("user.update", dict(userid=self.operator, passwd=self.password, current_passwd=self.password))
            self.api.session = None
            self.api.session = self.api("user.login", dict(username=self.args.admin, password=self.password))

    def verify(self):
        with self.stage("驗證鎖定結果"):
            errors = []

            def require(ok, label):
                if not ok:
                    errors.append(label)
                    print("不符", label)

            require(str(self.groups.get("Disabled", {}).get("users_status")) == "1", "Disabled users_status")
            service = self.service()
            account = self.users.get(service, {})
            require(service and group_names(account) == ["API service"], "zbx-provision 群組 API service")
            require((account.get("role") or {}).get("name") == "Provisioner", "zbx-provision 角色 Provisioner")
            tokens = self.api.tokens()
            require(len(tokens) == 1, "token 數量")
            for t in tokens:
                require(t["name"] == TOKEN, f"token 名稱 {t['name']!r}")
                require(t["userid"] == service, f"token 擁有者 {t['name']!r}")
            auth = self.api("authentication.get", {})
            for k in AUTH:
                require(str(auth.get(k, 0 if k == "http_auth_enabled" else None)) == "0", k)
            rows = self.directories()
            try:
                ldap = ldap_directory(rows)
            except Failure:
                ldap = {}
            did = ldap.get("userdirectoryid")
            require(len(rows) == 1 and did, f"唯一 LDAP 目錄，目前有 {[d['name'] for d in rows]}")
            require(did and auth.get("ldap_userdirectoryid") == did, "預設 LDAP 目錄")
            try:
                names = exclusions(ldap.get("search_filter", ""))
            except Failure:
                names = []
            require(self.name in names, "LDAP 排除清單")
            for k, v in REFS.items():
                require(ldap.get(k) == v, k)
            admins = []
            for uid, u in self.users.items():
                name = u["username"]
                groups = group_names(u)
                directory = u["userdirectoryid"]
                if directory == "0" and uid not in (service, self.operator):
                    require("Disabled" in groups, f"{name!r} 未加入 Disabled")
                    require(not super_admin(u), f"{name!r} 仍是本機超級管理者")
                if normalize(name) == self.name and directory != "0":
                    require(directory == did and groups == ["Disabled"], f"殘留帳號 {name!r}")
                if directory == did and super_admin(u):
                    admins.append(name)
            print("LDAP 超級管理者", admins)
            for table, label in (("script", "全域腳本"), ("action", "動作"), ("report", "排程報表"), ("connector", "connector")):
                print("請人工檢查", label, [r["name"] for r in self.api(table + ".get", {"output": ["name"]})])
            if errors:
                raise Failure(f"{len(errors)} 項不符")


def main():
    args = arguments()
    api = API(args.url)
    op = Lockdown(api, args) if args.command == "lockdown" else Operation(api, args)
    audit = Audit(args)
    started = False
    rc = 1
    try:
        op.step = "讀取密碼與登入"
        if args.password_file:
            password = Path(args.password_file).read_text().rstrip("\r\n")
        else:
            password = getpass.getpass("Zabbix 管理者密碼：")
        if args.command == "lockdown":
            started = True
            audit.record(args.phase + ".start")
            op.run(audit, password)
        else:
            api.session = api("user.login", {"username": args.admin, "password": password})
            op.step = "預查"
        if args.command == "lockdown":
            rc = 0
        elif args.command == "check":
            rc = check(api, args.target)
        elif not op.preflight():
            rc = 0
        else:
            op.confirm()
            if args.command != "preview":
                started = True
                audit.record("start")
                op.step = "取得執行鎖"
                with api.lock(op.groups.get(LOCK) if args.break_lock else None):
                    op.step = "鎖內預查"
                    if op.preflight(locked=True):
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
                print("警告：登出失敗", exc)
        if started:
            audit.record("end", "ok" if rc == 0 else "failed")
            for line in audit.unsent:
                print(line)
    return 4 if rc == 0 and audit.unsent else rc


if __name__ == "__main__":
    sys.stdout.reconfigure(errors="backslashreplace")
    sys.stderr.reconfigure(errors="backslashreplace")
    try:
        sys.exit(main())
    except Failure as error:
        print(error, file=sys.stderr)
        sys.exit(error.rc)
