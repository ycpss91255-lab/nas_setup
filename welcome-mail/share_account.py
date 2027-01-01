import base64
import configparser
import json
import os
import random
import re
import stat
import string
import subprocess
import sys
import time
from itertools import chain
from types import SimpleNamespace
from urllib.parse import urlencode

from share_link import ShareLinkError, ShareLinks, base, xml_field


PASSWD = "/etc/passwd"
GROUP = "/etc/group"
SMB_CONF = "/etc/config/smb.conf"
ENV = "/share/Container/welcome-mail/.env"
RIGHTS = dict(AFP="0", FTP="0", SAMBA="0", WEBDAV="0", WFM="1", QsyncServer="0")
WIZARD = "/priv/privWizard.cgi?wiz_func="


class Session(ShareLinks):
    def __init__(self):
        super().__init__(None, None, None)
        self.sid = None
        self.is_admin = None

    def post(self, endpoint, **fields):
        url = base + endpoint + ("&" if "?" in endpoint else "?") + "sid=" + self.sid
        xml = self._curl(url, [("data", urlencode(fields))]).decode("utf-8")
        if xml_field(xml, "result") not in ("", "0"):
            raise ShareLinkError("NAS 設定失敗")
        return xml

    def rights_ok(self, user):
        xml = self.post(WIZARD + "get_app_privilege", username=user)
        apps = re.findall(r"<app>(.*?)</app>", xml, re.S)
        rights = {}
        for app in apps:
            app = re.sub(r"\s+", "", app)
            rights[xml_field(app, "name")] = xml_field(app, "privilege")
        return rights == RIGHTS and len(apps) == len(rights)

    def set_rights(self, user):
        fields = {}
        for i, (name, value) in enumerate(RIGHTS.items(), 1):
            fields[f"app_name{i}"] = name
            fields[f"app_privilege{i}"] = value
        self.post(WIZARD + "set_app_privilege", username=user, **fields)

    def create_user(self, user, password, share, deny):
        self.post("/wizReq.cgi?wiz_func=user_create&action=add_user",
                  set_app_privilege=0, rd_share_len=1, rd_share0=share, rw_share_len=0,
                  no_share_len=len(deny), **{f"no_share{i}": name for i, name in enumerate(deny)},
                  gp_len=1, gp0="everyone", hidden="no", oplocks=1, create_priv=0, comment="",
                  vol_no=3, a_username=user, a_passwd=base64.b64encode(password), a_email="",
                  email="", ps="", a_description="welcome-mail share links", recursive=0,
                  force_change_pw=0, send_mail=0, recycle_bin=0, recycle_bin_administrators_only=0)
        wait_local(user, True)

    def delete_user(self, user):
        self.post("/priv/privRequest.cgi", subfunc="user", apply=1, fork_del=1, del_cnt=1,
                  user_list=user, delete_userhome="true")
        wait_local(user, False)

    def directory_users(self):
        xml = re.sub(r"\s+", "", self.post(
            "/application/appRequest.cgi?subfunc=ldapserver&apply=1&to_do=getLdapUserList",
            filter="", lower=0, upper=1000))
        users = re.findall("<user>(.*?)</user>", xml)
        if xml_field(xml, "totalUser") != str(len(users)):
            raise ShareLinkError("目錄服務帳號清單不完整")
        return {xml_field(entry, "name").casefold() for entry in users}

    def listing(self, func, **fields):
        return json.loads(self._request(func, [("data", urlencode(fields))]))


def read_lines(path):
    with open(path, encoding="utf-8") as source:
        return source.read().splitlines()


def local(user):
    return any(line.startswith(user + ":") for line in read_lines(PASSWD))


def wait_local(user, exists):
    for second in range(61):
        if local(user) == exists:
            return
        if second < 60:
            time.sleep(1)
    raise ShareLinkError("等待本機帳號更新逾時，保留密碼檔")


def administrator(user):
    for line in read_lines(GROUP):
        if line.startswith("administrators:"):
            return user in line.split(":")[3].split(",")
    raise ShareLinkError("找不到管理員群組")


def password_file(path, create=False):
    if create and not os.path.exists(path):
        rng = random.SystemRandom()
        while True:
            password = "".join(rng.choice(string.ascii_letters + string.digits) for _ in range(32))
            if all(any(test(c) for c in password) for test in (str.islower, str.isupper, str.isdigit)):
                break
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as out:
            os.fchmod(fd, 0o600)
            print(password, file=out)
    mode = os.lstat(path).st_mode
    if not stat.S_ISREG(mode) or stat.S_IMODE(mode) != 0o600:
        raise ShareLinkError("分享帳號密碼檔權限必須為 600")
    with open(path, "rb") as source:
        password = source.readline().rstrip(b"\n")
    if not password:
        raise ShareLinkError("分享帳號密碼檔第一行為空")
    return password


def shares():
    config = configparser.ConfigParser(interpolation=None, strict=False)
    with open(SMB_CONF, encoding="utf-8") as source:
        config.read_file(source)
    return config


def share_ok(user, share):
    config = shares()
    for name in config.sections():
        section = config[name]
        if user in re.findall(r'"([^"]*)"', section.get("write list", "")):
            return False
        if (user in re.findall(r'"([^"]*)"', section.get("read list", ""))) != (name == share):
            return False
    return share in config


def paths(share, subfolder):
    root = shares()[share]["path"].strip('"')
    folder = os.path.join(root, subfolder)
    real_root = os.path.realpath(root)
    real_folder = os.path.realpath(folder)
    if (not os.path.isabs(root) or not os.path.isdir(folder) or real_folder == real_root
            or os.path.commonpath([real_root, real_folder]) != real_root):
        raise ShareLinkError("找不到分享子資料夾")
    return root, folder


def tree(path):
    yield path
    if os.path.isdir(path):
        for name in os.listdir(path):
            child = os.path.join(path, name)
            if not os.path.islink(child):
                yield from tree(child)


def acl(user, root, folder, action="check"):
    entry = "u:" + user
    ok = True
    pattern = re.compile(r"^(default:)?user:" + re.escape(user) + r":([rwx-]+)(?:\s+#effective:([rwx-]+))?", re.M)
    for path in chain([] if action == "remove" else [root], tree(folder)):
        data = subprocess.check_output(["getfacl", "-p", path], stderr=subprocess.DEVNULL).decode("utf-8")
        entries = {prefix: (mode, effective or mode) for prefix, mode, effective in pattern.findall(data)}
        if action == "remove":
            for prefix in entries:
                subprocess.check_call(["setfacl", "-n", "-x", prefix + entry, path], stderr=subprocess.DEVNULL)
            continue
        directory = os.path.isdir(path)
        valid = ("r-x",) if directory else ("r--", "r-x")
        prefixes = ("", "default:") if directory and path != root else ("",)
        if "default:" in entries and "default:" not in prefixes:
            ok = False
        for prefix in prefixes:
            mode, effective = entries.get(prefix, ("", ""))
            if "w" not in mode and effective in valid:
                continue
            ok = False
            if action == "install" and path != root and mode not in valid:
                subprocess.check_call(["setfacl", "-n", "-m", prefix + entry + ":" + valid[0], path],
                                      stderr=subprocess.DEVNULL)
    return ok


def check(args, admin, reader):
    user = args.share_user
    share, subfolder = args.share_path[1:].split("/", 1)
    failed = False

    def report(label, test):
        nonlocal failed
        try:
            ok = test()
        except Exception:
            ok = False
        print(label, "正常" if ok else "異常")
        if not ok:
            failed = True
        return ok

    report("管理員登入與權限", lambda: admin.is_admin == "1")
    report("本機帳號", lambda: local(user))
    report("未加入管理員群組", lambda: not administrator(user))
    password = report("密碼檔與權限", lambda: password_file(args.share_password_file))
    if args.action == "check" and password:
        try:
            reader.login(user, password)
        except ShareLinkError:
            pass
    report("分享帳號登入", lambda: reader.sid)
    report("分享帳號無管理員權限", lambda: reader.is_admin == "0")
    report("應用程式僅允許 File Station", lambda: admin.is_admin == "1" and admin.rights_ok(user))
    report("共用資料夾唯讀範圍", lambda: share_ok(user, share))
    report("根目錄與子資料夾存取權限", lambda: acl(user, *paths(share, subfolder)))
    report("File Station 列出資料夾", lambda: reader.sid and isinstance(reader.listing(
        "get_list", is_iso=0, list_mode="all", path=args.share_path, dir="ASC",
        limit=50, sort="filename", start=0).get("datas"), list))
    return int(failed)


def run(args):
    admin, reader = Session(), Session()
    user, path = args.share_user, args.share_password_file
    share, subfolder = args.share_path[1:].split("/", 1)
    try:
        admin.login(args.admin_user, sys.stdin.buffer.readline().rstrip(b"\n"))
    except ShareLinkError:
        if args.action != "check":
            raise
    if args.action == "check":
        return check(args, admin, reader)
    if admin.is_admin != "1":
        raise ShareLinkError("需要 NAS 管理員權限")

    remove = args.action == "remove"
    if remove:
        if os.path.exists(ENV) and f"SHARE_USER='{user}'" in read_lines(ENV):
            raise ShareLinkError("歡迎信仍在使用此帳號，請先移除服務或更換帳號")
    else:
        root, folder = paths(share, subfolder)
        real_root = os.path.realpath(root)
        if os.path.commonpath([real_root, os.path.realpath(path)]) == real_root:
            raise ShareLinkError("密碼檔不可放在共用資料夾內")

    exists = local(user)
    if not exists:
        if user.casefold() in admin.directory_users():
            raise ShareLinkError("不可操作目錄服務帳號，如需刪除請至 NAS 網頁處理")
        if remove:
            print("帳號已不存在")
            if os.path.exists(path):
                print(f"密碼檔 {path} 如不再需要，請手動刪除")
            return 0
    if administrator(user):
        raise ShareLinkError("不可操作管理員帳號，如需刪除請至 NAS 網頁處理")
    try:
        password = password_file(path, create=not exists)
        if not exists:
            admin.create_user(user, password, share, args.deny_share)
        reader.login(user, password)
    except (OSError, ShareLinkError) as exc:
        if remove:
            raise ShareLinkError("無法驗證帳號，請至 NAS 網頁手動刪除") from exc
        raise
    if reader.is_admin != "0":
        raise ShareLinkError("無法確認分享帳號無管理員權限，如需刪除請至 NAS 網頁處理")
    if remove:
        page = reader.listing("get_share_list", start=0, limit=100, sort="filename", dir="ASC")
        if page.get("status", 1) != 1 or str(page.get("total")) != "0" or page.get("datas"):
            raise ShareLinkError("請先確認並撤銷此帳號的所有分享連結")
        acl(user, *paths(share, subfolder), action="remove")
        admin.delete_user(user)
        os.unlink(path)
        print("已移除分享帳號、家目錄與密碼檔")
        return 0

    if not admin.rights_ok(user):
        admin.set_rights(user)
    acl(user, root, folder, "install")
    return check(args, admin, reader)


def main():
    argv = iter(sys.argv[1:])
    args = SimpleNamespace(action=next(argv, None), deny_share=[])
    if args.action not in ("install", "check", "remove"):
        sys.exit("Expected install, check or remove")
    required = ("--admin-user", "--share-user", "--share-password-file", "--share-path")
    for option in argv:
        if option not in required and option != "--deny-share":
            sys.exit(f"Unknown option {option}")
        value = next(argv, None)
        if not value or value.startswith("--"):
            sys.exit(f"Missing value for {option}")
        if option == "--deny-share":
            args.deny_share.append(value)
        else:
            setattr(args, option[2:].replace("-", "_"), value)
    for option in required:
        if not hasattr(args, option[2:].replace("-", "_")):
            sys.exit(f"Missing {option}")
    try:
        return run(args)
    except ShareLinkError as exc:
        print("錯誤:", exc, file=sys.stderr)
    except (OSError, ValueError, KeyError, configparser.Error, subprocess.SubprocessError):
        print("錯誤:請檢查 NAS 設定、密碼檔及資料夾權限", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
