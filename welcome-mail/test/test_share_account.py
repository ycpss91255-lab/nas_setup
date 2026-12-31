import base64
import contextlib
import io
import json
import os
import pwd
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from urllib.parse import parse_qsl, unquote, urlsplit

import share_account
import share_link


USER = "mail-reader"
ADMIN = "operator"
PATH = "/Docs/新人 資料"
PASSWORD = "ShareSecret???~~~"
RIGHTS = dict(AFP=0, FTP=0, SAMBA=0, WEBDAV=0, WFM=1, QsyncServer=0)
OK = "<QDocRoot><result>0</result></QDocRoot>"


class NasPythonTest(unittest.TestCase):
    def test_import_without_modules_missing_on_nas(self):
        program = ("import sys\n"
                   "for name in ('argparse', 'getopt', 'pathlib', 'pyexpat', 'secrets'):\n"
                   "    sys.modules[name] = None\n"
                   "import share_account\n")
        result = subprocess.run([sys.executable, "-B", "-S", "-c", program], stderr=subprocess.PIPE, text=True,
                                cwd=Path(share_account.__file__).parent)
        self.assertEqual(result.returncode, 0, result.stderr)


class ShareAccountTest(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.passwd = root / "passwd"
        self.group = root / "group"
        self.smb = root / "smb.conf"
        self.env = root / ".env"
        self.enterContext(patch.multiple(share_account, PASSWD=self.passwd, GROUP=self.group,
                                         SMB_CONF=self.smb, ENV=self.env))
        self.password = root / "password"
        self.password.write_text(PASSWORD + "\n")
        self.password.chmod(0o600)
        self.root = root / "real"
        self.folder = self.root / "新人 資料"
        self.child = self.folder / "sub"
        self.child.mkdir(parents=True)
        self.file = self.child / "guide"
        self.file.touch()
        self.tree = [self.folder, self.child, self.file]
        self.acl = {self.root: "r-x", self.folder: "r-x", self.child: "r-x", self.file: "r--"}
        self.defaults = {self.folder: "r-x", self.child: "r-x"}
        self.local(True)
        self.group.write_text("administrators:x:0:operator,mail-reader2\n")
        self.env.write_text("SHARE_USER='mail-reader2'\n")
        self.directory = False
        self.admins = {ADMIN}
        self.login_error = None
        self.credentials = {ADMIN: "AdminSecret", USER: PASSWORD}
        self.rights = RIGHTS.copy()
        self.listing = {"datas": []}
        self.links = {"total": 0}
        self.pending = None
        self.delay = 2
        self.enterContext(patch("pwd.getpwnam", self.lookup))
        self.enterContext(patch("time.sleep", self.sleep))
        self.enterContext(patch("time.time", lambda: self.elapsed))
        self.enterContext(patch("time.monotonic", lambda: self.elapsed))
        self.enterContext(patch("subprocess.run", self.command))
        self.enterContext(patch("subprocess.check_call", lambda *a, **kw: self.command(*a, **kw).returncode))
        self.enterContext(patch("subprocess.Popen", side_effect=AssertionError("unexpected subprocess")))
        self.enterContext(patch.object(share_account, "open", self.ascii_open, create=True))

    def ascii_open(self, path, mode="r", encoding=None):
        return open(path, mode, encoding=encoding or (None if "b" in mode else "ascii"))

    def local(self, exists):
        self.passwd.write_text("mail-reader2:x:99:100:Other:/home:/bin/sh\n" +
                               ("mail-reader:x:101:100:Mail:/home:/bin/sh\n" if exists else ""))
        reader = ', "mail-reader"' if exists else ""
        self.smb.write_text(f'[Docs]\n path = {self.root}\n read list = "other"{reader}\n'
                            ' write list = "mail-reader2"\n[Other]\n comment = 共用\n read list = "other"\n write list = "other"\n')

    def lookup(self, name):
        if not self.directory and name + ":" not in self.passwd.read_text():
            raise KeyError(name)
        return pwd.struct_passwd((name, "x", 101, 100, "", "/", "/bin/sh"))

    def sleep(self, seconds):
        self.elapsed += seconds
        self.assertLessEqual(self.elapsed, 60)
        if self.pending is not None and self.elapsed >= self.delay:
            self.assertTrue(self.password.exists())
            self.local(self.pending)
            self.pending = None

    def command(self, args, **kwargs):
        args = list(map(str, args))
        self.logs.append(str((args, kwargs.get("env", os.environ))))
        if args[0] == "curl":
            data = kwargs["input"]
            body = self.curl(args, data.decode() if isinstance(data, bytes) else data)
        else:
            body = self.facls(args)
        return subprocess.CompletedProcess(args, 0, body if kwargs.get("text") else body.encode())

    def facls(self, args):
        path = Path(args[-1])
        self.assertIn(path, [self.root] + self.tree)
        recursive = "-R" in args
        paths = [p for p in [self.root] + self.tree if p == path or recursive and path in p.parents]
        if args[0] == "getfacl":
            return "".join(f"# file: {p}\nuser::rwx\nuser:other:rwx\n" +
                           (f"user:{USER}:{self.acl[p]}\n" if p in self.acl else "") +
                           "group::r-x\nmask::rwx\nother::---\n" +
                           (f"default:user:{USER}:{self.defaults[p]}\n" if p in self.defaults else "") +
                           "\n" for p in paths)
        self.assertEqual(args[0], "setfacl")
        self.changes.append("acl")
        remove = "-x" in args
        for entry in args[args.index("-x" if remove else "-m") + 1].split(","):
            default = "-d" in args or entry.startswith(("d:", "default:"))
            table = self.defaults if default else self.acl
            self.assertRegex(entry, r"^(?:(?:d|default):)?(?:u|user):mail-reader" +
                             ("$" if remove else ":r-x$" if default else ":rX$"))
            if not remove and not default:
                self.assertTrue(recursive)
                self.assertEqual(path, self.folder)
            for p in paths:
                if remove:
                    table.pop(p, None)
                else:
                    self.assertFalse(default and p.is_file())
                    table[p] = "r-x" if p.is_dir() else "r--"
        return ""

    def curl(self, args, data):
        if args[-1] == share_link.base + "/authLogin.cgi":
            self.assertIn("@-", args)
            form = dict(parse_qsl(data))
            name = form["user"]
            self.logins.append(name)
            if self.login_error and name == USER:
                if isinstance(self.login_error, Exception):
                    raise self.login_error
                return self.login_error
            if base64.b64decode(form["pwd"]).decode() != self.credentials[name]:
                return "<authPassed>0</authPassed><user>unexpectedNASname</user>"
            sid = "A1" if name == ADMIN else "U1"
            return (f"<authPassed>1</authPassed><authSid>{sid}</authSid>"
                    f"<isAdmin><![CDATA[{int(name in self.admins)}]]></isAdmin>")
        self.assertIn("-K -", " ".join(args))
        config = dict(re.findall(r'^(\S+)\s*=\s*"(.*)"$', data, re.M))
        self.assertTrue(config["url"].startswith(share_link.base + "/"))
        url = urlsplit(config["url"])
        endpoint = url.path[len("/cgi-bin/"):]
        query = dict(parse_qsl(url.query))
        form = dict(parse_qsl(config["data"], keep_blank_values=True))
        if endpoint == "filemanager/utilRequest.cgi":
            self.assertEqual(query["sid"], "U1")
            self.assertIn(USER, self.logins)
            self.reads.append(query["func"])
            if query["func"] == "get_share_list":
                return json.dumps(self.links)
            self.assertEqual(query["func"], "get_list")
            self.assertEqual(form, dict(is_iso="0", list_mode="all", path=PATH, dir="ASC",
                                        limit="50", sort="filename", start="0"))
            return json.dumps(self.listing)
        self.assertEqual(query.pop("sid"), "A1")
        self.assertIn(ADMIN, self.logins)
        if endpoint == "wizReq.cgi":
            self.changes.append("create")
            self.assertEqual(query, dict(wiz_func="user_create", action="add_user"))
            password = self.password.read_text().splitlines()[0]
            self.assertEqual(self.password.stat().st_mode & 0o7777, 0o600)
            self.assertEqual(form, dict(set_app_privilege="0", rd_share_len="1", rd_share0="Docs",
                rw_share_len="0", no_share_len=str(len(self.deny)), gp_len="1", gp0="everyone",
                hidden="no", oplocks="1", create_priv="0", comment="", vol_no="3", a_username=USER,
                a_passwd=base64.b64encode(password.encode()).decode(), a_email="", email="", ps="",
                a_description="welcome-mail share links", recursive="0", force_change_pw="0",
                send_mail="0", recycle_bin="0", recycle_bin_administrators_only="0",
                **{f"no_share{i}": name for i, name in enumerate(self.deny)}))
            self.credentials[USER] = password
            self.acl[self.root] = "r-x"
            self.pending = True
        elif endpoint == "priv/privWizard.cgi":
            self.assertEqual(form.pop("username"), USER)
            if query["wiz_func"] == "get_app_privilege":
                self.reads.append("rights")
                self.assertFalse(form)
                return "<QDocRoot>" + "".join(
                    f"<app>\n <name> \n<![CDATA[{key}]]> </name>\n"
                    f" <privilege> <![CDATA[{value}]]>\n</privilege>\n</app>"
                    for key, value in self.rights.items()) + "</QDocRoot>"
            self.changes.append("rights")
            self.assertEqual(query["wiz_func"], "set_app_privilege")
            self.rights = {form.pop(f"app_name{i}"): int(form.pop(f"app_privilege{i}")) for i in range(1, 7)}
            self.assertEqual(self.rights, RIGHTS)
            self.assertFalse(form)
        else:
            self.assertEqual(endpoint, "priv/privRequest.cgi")
            self.changes.append("delete")
            self.assertEqual(form, dict(subfunc="user", apply="1", fork_del="1", del_cnt="1",
                                        user_list=USER, delete_userhome="true"))
            self.assertIn("get_share_list", self.reads)
            self.assertFalse(self.acl or self.defaults)
            self.pending = False
        return OK

    def snapshot(self):
        return [(p, p.read_bytes(), p.stat().st_mode, p.stat().st_ino, p.stat().st_mtime_ns)
                for p in sorted(self.passwd.parent.rglob("*")) if p.is_file()]

    def invoke(self, action, status=0, deny=(), unchanged=False):
        self.logs, self.changes, self.reads, self.logins = [], [], [], []
        self.elapsed = 0
        self.deny = deny
        before = self.snapshot()
        args = ["share_account.py", action, "--admin-user", ADMIN, "--share-user", USER,
                "--share-path", PATH, "--share-password-file", str(self.password)]
        for name in deny:
            args.extend(["--deny-share", name])
        output = io.StringIO()
        stdin = io.TextIOWrapper(io.BytesIO(b"AdminSecret\n"))
        with patch.object(sys, "argv", args), patch.object(sys, "stdin", stdin), \
                contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
            try:
                result = share_account.main()
            except SystemExit as exc:
                result = exc.code
        out = output.getvalue()
        for secret in ["AdminSecret", PASSWORD, self.credentials[USER]]:
            for value in [secret, base64.b64encode(secret.encode()).decode()]:
                self.assertNotIn(value, unquote(out + str(self.logs)))
        self.assertNotIn("unexpectedNASname", out)
        self.assertEqual(result or 0, status, out)
        self.assertEqual(len(self.logins), len(set(self.logins)))
        if action == "check" or unchanged:
            self.assertEqual(self.changes, [])
            self.assertEqual(self.snapshot(), before)
        if action == "check" or action == "install" and not status:
            lines = out.strip().splitlines()
            self.assertGreaterEqual(len(lines), 8)
            for line in lines:
                self.assertEqual(len(re.findall("正常|異常", line)), 1, line)
                self.assertRegex(re.sub("正常|異常", "", line), "[一-鿿]")
            self.assertEqual("異常" in out, bool(status))
        return out

    def stop(self, action):
        return self.invoke(action, 1, unchanged=True)

    def missing(self):
        self.local(False)
        self.password.unlink()
        self.acl.clear()
        self.defaults.clear()
        self.rights["FTP"] = 1

    def test_check(self):
        for mode in ("r--", "r-x"):
            self.acl[self.file] = mode
            self.invoke("check")
            self.assertCountEqual(self.logins, [ADMIN, USER])
            self.assertCountEqual(self.reads, ["rights", "get_list"])

    def test_check_continues_after_refusal(self):
        self.credentials[USER] = "DifferentSecret"
        self.rights["FTP"] = 1
        self.acl.clear()
        self.local(False)
        out = self.stop("check")
        self.assertGreaterEqual(out.count("異常"), 6)
        self.assertIn("正常", out)
        self.assertEqual(self.logins.count(USER), 1)
        self.assertIn("rights", self.reads)
        self.assertNotIn("get_list", self.reads)

    def test_login_never_retried(self):
        for self.login_error in ("<authPassed>0</authPassed><need_2sv>1</need_2sv>",
                                 subprocess.CalledProcessError(28, "curl")):
            for action in ("install", "check", "remove"):
                self.stop(action)
                self.assertCountEqual(self.logins, [ADMIN, USER])

    def test_check_admin_login_failure(self):
        self.credentials[ADMIN] = "DifferentSecret"
        out = self.stop("check")
        self.assertGreaterEqual(out.count("異常"), 1)
        self.assertNotIn("rights", self.reads)
        self.assertIn("get_list", self.reads)

    def test_check_local_account(self):
        self.passwd.write_text("mail-reader2:x:101:100:Mail:/home:/bin/sh\n")
        self.stop("check")

    def test_check_password(self):
        self.password.chmod(0o640)
        self.stop("check")
        self.password.unlink()
        self.stop("check")
        self.assertNotIn(USER, self.logins)

    def test_check_rights_and_listing(self):
        for app in list(RIGHTS) + ["Extra"]:
            with patch.dict(self.rights, {app: 1 - RIGHTS.get(app, 0)}):
                self.stop("check")
                self.assertIn("get_list", self.reads)
        for self.listing in ({}, {"datas": {}}, {"datas": None}):
            self.stop("check")

    def test_check_share_lists(self):
        good = self.smb.read_text()
        for old in ('"mail-reader"', '"mail-reader2"', 'read list = "other"\n', 'write list = "other"'):
            with self.subTest(old=old):
                new = '"mail-reader2"' if old == '"mail-reader"' else old.replace('"', '"mail-reader", "', 1)
                self.smb.write_text(good.replace(old, new))
                self.stop("check")

    def test_check_acl(self):
        for table in (self.acl, self.defaults):
            for path in list(table):
                for mode in (None, "rwx", "--x", "r--"):
                    if path == self.file and mode == "r--":
                        continue
                    with self.subTest(path=path, mode=mode, default=table is self.defaults), patch.dict(table):
                        if mode:
                            table[path] = mode
                        else:
                            del table[path]
                        self.stop("check")
        self.defaults[self.root] = "r-x"
        self.stop("check")

    def test_install_and_repeat(self):
        self.missing()
        opened = []
        real_open = os.open

        def record(path, flags, mode=0o777, **kwargs):
            if Path(path) == self.password:
                opened.append(flags)
            return real_open(path, flags, mode, **kwargs)

        with patch("os.open", record):
            self.invoke("install", deny=["Home", "Other"])
        self.assertTrue(any(flags & os.O_EXCL and flags & os.O_CREAT for flags in opened))
        password = self.password.read_text().rstrip("\n")
        self.assertRegex(password, r"^[a-zA-Z0-9]{32}$")
        for pattern in ("[A-Z]", "[a-z]", "[0-9]"):
            self.assertRegex(password, pattern)
        self.assertEqual(self.logins, [ADMIN, USER])
        self.assertEqual(self.changes[:1], ["create"])
        self.assertEqual(self.changes.count("rights"), 1)
        self.assertIn("acl", self.changes)
        self.assertIn("get_list", self.reads)
        self.assertGreaterEqual(self.reads.count("rights"), 2)
        self.assertIsNone(self.pending)
        self.invoke("install", unchanged=True)
        self.assertEqual(self.logins, [ADMIN, USER])

    def test_interrupted_install(self):
        self.local(False)
        before = self.password.stat()
        self.env.unlink()
        self.invoke("install")
        self.assertEqual(self.credentials[USER], PASSWORD)
        self.assertEqual(self.password.stat().st_mtime_ns, before.st_mtime_ns)
        self.assertEqual(self.changes, ["create"])

    def test_install_repairs_only_differences(self):
        self.rights["WFM"] = 0
        self.invoke("install")
        self.assertEqual(self.changes, ["rights"])
        del self.defaults[self.child]
        self.invoke("install")
        self.assertEqual(set(self.changes), {"acl"})
        self.assertEqual(self.defaults[self.child], "r-x")
        self.assertEqual(self.password.read_text(), PASSWORD + "\n")

    def test_install_returns_failed_check(self):
        self.listing = {}
        self.assertIn("異常", self.stop("install"))
        self.assertEqual(self.logins, [ADMIN, USER])

    def test_install_preconditions(self):
        self.missing()
        with patch.dict(self.credentials, {ADMIN: "wrong"}):
            self.stop("install")
            self.assertEqual(self.logins, [ADMIN])
        self.admins.clear()
        self.stop("install")
        self.assertEqual(self.logins, [ADMIN])
        self.admins.add(ADMIN)
        self.folder.rename(self.root / "elsewhere")
        self.stop("install")
        self.assertEqual(self.logins, [ADMIN])

    def test_directory_account(self):
        self.missing()
        self.directory = True
        self.stop("install")
        self.password.write_text(PASSWORD)
        self.password.chmod(0o600)
        self.stop("remove")

    def test_administrator(self):
        self.group.write_text("administrators:x:0:ops,mail-reader,other\n")
        for action in ("check", "install", "remove"):
            self.stop(action)
        self.group.write_text("administrators:x:0:ops\n")
        self.admins.add(USER)
        for action in ("check", "install", "remove"):
            self.stop(action)

    def test_existing_account_requires_password(self):
        self.rights["FTP"] = 1
        self.credentials[USER] = "DifferentSecret"
        for action in ("install", "remove"):
            out = self.stop(action)
            self.assertEqual(self.logins, [ADMIN, USER])
            if action == "remove":
                self.assertRegex(out, "網頁|網路介面")
        self.password.unlink()
        self.stop("install")
        self.assertRegex(self.stop("remove"), "網頁|網路介面")

    def test_bad_password_file(self):
        for exists in (True, False):
            self.local(exists)
            for mode, value in [(0o644, PASSWORD), (0o600, ""), (0o600, "\nsecond")]:
                self.password.write_text(value)
                self.password.chmod(mode)
                self.stop("install")
        self.password = self.root / "absent" / "password"
        self.stop("install")

    def test_create_timeout(self):
        self.missing()
        self.delay = 100
        self.invoke("install", 1)
        self.assertEqual(self.changes, ["create"])
        self.assertEqual(self.logins, [ADMIN])
        self.assertTrue(self.password.exists())

    def test_remove_requires_admin(self):
        self.admins.clear()
        self.stop("remove")
        self.assertEqual(self.logins, [ADMIN])

    def test_remove_in_use(self):
        self.env.write_text("OTHER='x'\nSHARE_USER='mail-reader'\nSHARE_PATH='/Docs/new'\n")
        self.stop("remove")
        self.env.unlink()
        self.links = {"total": 1, "datas": [{"ssid": "a" * 32, "filename": "/Other"}]}
        self.assertRegex(self.stop("remove"), "撤銷|撤回")
        self.assertIn("get_share_list", self.reads)

    def test_remove_twice(self):
        self.defaults[self.root] = "r-x"
        self.invoke("remove")
        self.assertEqual(self.logins, [ADMIN, USER])
        self.assertEqual(set(self.changes), {"acl", "delete"})
        self.assertEqual(self.changes.count("delete"), 1)
        self.assertIsNone(self.pending)
        self.assertFalse(self.password.exists())
        self.assertTrue(self.invoke("remove", unchanged=True).strip())
        self.assertNotIn(USER, self.logins)

    def test_remove_orphan_password(self):
        self.local(False)
        self.assertTrue(self.invoke("remove").strip())
        self.assertEqual(self.changes, [])
        self.assertFalse(self.password.exists())

    def test_remove_timeout_keeps_password(self):
        self.delay = 61
        self.invoke("remove", 1)
        self.assertIn("delete", self.changes)
        self.assertGreaterEqual(self.elapsed, 59)
        self.assertTrue(self.password.exists())
