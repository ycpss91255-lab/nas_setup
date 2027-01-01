import base64
import fcntl
import contextlib
import io
import json
import os
import re
import smtplib
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import call, patch
from urllib.parse import unquote
from uuid import uuid4

import welcome


FOLDER = "/New Members"
OLD = "a" * 32
OTHER = "b" * 32
URL = "https://nas.invalid/smartshare/"
REFUSED = "<QDocRoot><authPassed>0</authPassed></QDocRoot>"
LOGIN_FAILURE = "Welcome mail service cannot log in to the NAS, new accounts are waiting."
LOGIN_RECOVERY = ("Welcome mail service can log in to the NAS again, "
                  "failed at 2024-01-02 01:00, recovered at 2024-01-02 02:00.")
TEMPLATE = """實驗室帳號已建立
{name} 你好：
你的實驗室帳號已經建立好了。

帳號：{uid}
密碼：請詢問管理員。第一次登入 NAS 時要修改密碼，並設定兩步驟驗證（2FA）。

新人資料：{link_url}
連結密碼：{link_password}
連結到期日：{date}
線上開啟速度很慢，建議先下載再看。

這封信由系統自動寄出，請不要直接回覆。
"""


class DeliveryTest(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.directory = root / "state"
        self.directory.mkdir()
        self.state = self.directory / "notified.json"
        self.state.write_text("{}")
        self.pending = self.directory / "pending-link.json"
        self.template = Path(__file__).resolve().parents[1] / "template.txt"
        (root / "run").mkdir()
        (root / "run/mail-sender").write_text("sender@example.org\n")
        (root / "run/mail-app-pw").write_text("smtp-secret\n")
        (root / "run/share-password").write_text("nas-secret\n")

        def local_path(path, *parts):
            if path == "/app/template.txt":
                return self.template
            return root.joinpath(str(path).lstrip("/"), *parts)

        self.enterContext(patch("welcome.Path", side_effect=local_path))
        self.addCleanup(time.tzset)
        self.enterContext(patch.dict(os.environ, SHARE_USER="reader",
                                     SHARE_PATH=FOLDER, SYSLOG_HOST="log.invalid", LDAP_URI="ldaps://x",
                                     TZ="CST-8"))
        time.tzset()
        self.enterContext(patch("time.time", return_value=1704132000))
        self.key = str(uuid4())
        self.links = {OLD: FOLDER, OTHER: "/elsewhere"}
        self.events = []
        self.snapshots = []
        self.pending_at_send = []
        self.codes = []
        self.fail_create = False
        self.fail_delete = False
        self.list_error = None
        self.login_fault = self.directory / "fault-login"
        self.login_reply = "<QDocRoot><authPassed>1</authPassed><authSid>SID1</authSid></QDocRoot>"
        flock = fcntl.flock
        self.enterContext(patch("fcntl.flock", side_effect=lambda fd, mode: flock(fd, mode | fcntl.LOCK_NB)))
        self.real_run = subprocess.run
        self.enterContext(patch("subprocess.run", side_effect=self.curl))
        self.log = self.enterContext(patch("socket.create_connection"))
        self.err = self.enterContext(patch("welcome.syslog_err"))
        self.smtp = self.enterContext(patch("smtplib.SMTP_SSL"))
        self.client = self.smtp.return_value.__enter__.return_value
        self.client.send_message.side_effect = self.sent
        self.output = io.StringIO()
        self.enterContext(contextlib.redirect_stdout(self.output))
        self.enterContext(contextlib.redirect_stderr(self.output))

    def curl(self, args, **kwargs):
        if args[0] in ("mktemp", "mv", "stat", "chmod"):
            return self.real_run(args, **kwargs)
        self.assertEqual(args[0], "curl")
        data = kwargs["input"]
        if isinstance(data, bytes):
            data = data.decode()
        request = " ".join(args) + "\n" + data
        self.assertIn("https://127.0.0.1/cgi-bin/", request)
        if "authLogin.cgi" in request:
            self.events.append("login")
            encoded = base64.b64encode(b"nas-secret").decode()
            self.assertNotIn("nas-secret", str(args))
            self.assertNotIn(encoded, unquote(str(args)))
            self.assertIn("user=reader", data)
            self.assertIn("pwd=" + encoded, unquote(data))
            if isinstance(self.login_reply, Exception):
                raise self.login_reply
            body = self.login_reply
        else:
            self.assertIn("sid=SID1", request)
            reply = self.file_station(data)
            body = reply if isinstance(reply, str) else json.dumps(reply)
        return subprocess.CompletedProcess(args, 0, body if kwargs.get("text") else body.encode())

    def file_station(self, data):
        fd = os.open(self.directory, os.O_RDONLY)
        try:
            with self.assertRaises(BlockingIOError):
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        finally:
            os.close(fd)
        if "func=get_share_list" in data:
            if isinstance(self.list_error, Exception):
                raise self.list_error
            if self.list_error is not None:
                return self.list_error
            return dict(total=len(self.links), datas=[
                dict(ssid=k, filename=v, download_link=URL + k, expire_time=1704736800)
                for k, v in self.links.items()])
        if "func=delete_share" in data:
            key = re.search(r"ssids=([a-f0-9]{32})", data)[1]
            self.events.append(("delete", key))
            self.assertTrue(self.pending.exists())
            if not self.fail_delete:
                del self.links[key]
            return {"status": 1}
        self.assertIn("func=get_share_link", data)
        fields = dict(item.split("=", 1) for item in re.findall(r'data-urlencode = "([^"]+)"', data))
        self.events.append(("create", fields["link_name"]))
        self.snapshots.append(json.loads(self.pending.read_text()))
        self.assertEqual(fields["file_name"], FOLDER)
        self.assertEqual(fields["day"], "7")
        self.assertEqual(fields["access_enabled"], "true")
        self.assertRegex(fields["access_code"], "^[A-Za-z0-9]{16}$")
        self.codes.append(fields["access_code"])
        if self.fail_create:
            return {"status": 0}
        key = f"{len(self.codes):032x}"
        self.links[key] = FOLDER
        return dict(status=1, option=1, ssid=key, expire_time=1704736800,
                    links=[dict(ssid=key, filename=FOLDER, link_url=URL + key)])

    def sent(self, message):
        self.events.append(("mail", message["To"]))
        self.pending_at_send.append(self.pending.exists())
        return {}

    def automatic(self, count=1):
        def listen(sync):
            sync.syncrepl_refreshdone()
            for _ in range(count):
                sync.syncrepl_entry("uid=student", dict(uid=[b"student"], mail=[b"s@example.org"],
                                     gecos=["小明".encode()], cn=[b"wrong"]), self.key)

        with patch("welcome.listen", listen):
            self.assertEqual(welcome.daemon(), 0)

    def manual(self, *uids, dry_run=False):
        keys = {"student": self.key, "next": str(uuid4())}
        self.stderr = io.StringIO()
        return welcome.manual_send(uids, state_dir=self.directory, send=welcome.mailer(),
                                   lookup=lambda uid: (keys[uid], uid + "@example.org", uid, uid),
                                   dry_run=dry_run, out=io.StringIO(), err=self.stderr)

    def assert_fault(self):
        self.err.assert_called_once_with("log.invalid", "Welcome mail delivery failed.")
        self.assertEqual((self.directory / "fault-mail").read_text(), "mail")
        self.assertEqual(json.loads(self.state.read_text()), {})

    def test_template(self):
        self.assertEqual(self.template.read_text(), TEMPLATE)

    def test_gecos_fallback(self):
        for names in (None, [b""], [b"  \t"]):
            attrs = dict(uid=[b"student"], cn=[b"wrong"])
            if names is not None:
                attrs["gecos"] = names
            self.assertEqual(welcome.account_fields(attrs)[2], "student")

    def test_delivery_and_replay(self):
        self.log.side_effect = OSError()
        self.automatic(2)
        self.assertEqual(self.events, ["login", ("create", "student"), ("mail", "s@example.org")])
        self.assertEqual(self.snapshots, [dict(user="reader", path=FOLDER, ssids=[OLD])])
        self.assertEqual(self.pending_at_send, [True])
        self.log.assert_called_once()
        self.assertEqual(self.log.call_args.args[0], ("log.invalid", 514))
        self.err.assert_not_called()
        self.assertFalse(self.pending.exists())
        self.assertEqual(json.loads(self.state.read_text()), {self.key: True})
        key = f"{1:032x}"
        row = (self.directory / "share-links.tsv").read_text().strip().split("\t")
        self.assertEqual(row, [key, "student", "1704132000", "1704736800", "welcome-mail"])
        self.smtp.assert_called_once()
        self.assertEqual(self.smtp.call_args.args[:2], ("smtp.gmail.com", 465))
        self.client.login.assert_called_once_with("sender@example.org", "smtp-secret")
        self.client.send_message.assert_called_once()
        message = self.client.send_message.call_args.args[0]
        self.assertEqual(message["From"], "sender@example.org")
        self.assertEqual(message["To"], "s@example.org")
        expected = TEMPLATE.format(name="小明", uid="student", link_url=URL + key, link_password=self.codes[0], date="2024-01-09")
        self.assertEqual(message["Subject"] + "\n" + message.get_content(), expected)
        for secret in ("smtp-secret", "nas-secret", self.codes[0]):
            self.assertNotIn(secret, self.output.getvalue())

    def test_upgrade_skips_existing_uuid(self):
        self.state.write_text(json.dumps({self.key: True}))
        self.automatic()
        self.assertEqual(self.events, [])
        self.smtp.assert_not_called()

    def pending_entry(self, sync, uid, key):
        attrs = dict(uid=[uid.encode()], mail=[(uid + "@example.org").encode()])
        sync.syncrepl_entry("uid=" + uid, attrs, key)

    def test_refused_login_blocks_pending_accounts_once_per_round(self):
        success = self.login_reply
        self.login_reply = REFUSED
        time.time.return_value -= 3600
        accounts = {uid: str(uuid4()) for uid in ("alice", "bob", "carol")}

        def listen(sync):
            for uid, key in accounts.items():
                self.pending_entry(sync, uid, key)
            sync.syncrepl_refreshdone()

        self.err.side_effect = lambda *_: self.assertEqual(self.login_fault.read_text(), "1704128400")
        with patch("welcome.listen", listen), contextlib.redirect_stderr(io.StringIO()) as err:
            for count in (1, 2):
                self.assertEqual(welcome.daemon(), 0)
                self.assertEqual(self.events, ["login"] * count)
                self.err.assert_called_once_with("log.invalid", LOGIN_FAILURE)
                self.assertEqual(int(self.login_fault.read_text()), 1704128400)
                self.assertFalse((self.directory / "fault-mail").exists())
                self.assertEqual(json.loads(self.state.read_text()), {})
                if count == 1:
                    self.assertEqual(err.getvalue().splitlines(), ["ShareLoginError: 登入 NAS 失敗(reader),不重試"])
                    time.time.return_value += 60

            self.login_reply = success
            time.time.return_value = 1704132000
            self.err.side_effect = None
            self.assertEqual(welcome.daemon(), 0)
            self.assertEqual(json.loads(self.state.read_text()), dict.fromkeys(accounts.values(), True))
            self.assertEqual(welcome.daemon(), 0)
        self.assertEqual(self.err.call_args_list, [call("log.invalid", LOGIN_FAILURE),
                                                   call("log.invalid", LOGIN_RECOVERY)])
        self.assertFalse(self.login_fault.exists())
        self.assertEqual([e for e in self.events if e[0] == "mail"],
                         [("mail", uid + "@example.org") for uid in accounts])

    def test_login_marker_write_failure_reports_only_state(self):
        self.login_reply = REFUSED
        self.login_fault.symlink_to(self.directory / "missing" / "marker")
        with patch("welcome.listen", lambda sync: self.pending_entry(sync, "student", self.key)):
            self.assertEqual(welcome.daemon(), 1)
        self.err.assert_called_once_with("log.invalid", welcome.STATE_ERROR)
        self.assertEqual((self.directory / "fault").read_text(), "state")
        self.assertEqual(json.loads(self.state.read_text()), {})

    def refused_login_with_reconnect(self):
        self.login_reply = REFUSED
        accounts = [("alice", self.key), ("bob", str(uuid4()))]

        def listen(sync):
            sync.syncrepl_refreshdone()
            self.pending_entry(sync, *accounts.pop())
            if accounts:
                raise welcome.ldap.SERVER_DOWN()

        self.assertEqual(welcome.run(state_dir=self.directory, listen=listen, send=welcome.mailer(),
                                     report_err=welcome.report, sleep=lambda _: None), 0)
        self.assertEqual(accounts, [])
        self.assertEqual(self.events, ["login"])

    def test_refused_login_survives_ldap_reconnect(self):
        self.refused_login_with_reconnect()
        self.err.assert_called_once_with("log.invalid", LOGIN_FAILURE)

    def test_refused_probe_survives_ldap_reconnect(self):
        self.login_fault.write_text("1704128400")
        with contextlib.redirect_stderr(io.StringIO()) as err:
            self.refused_login_with_reconnect()
        self.assertEqual(err.getvalue().splitlines(), ["ShareLoginError: 登入 NAS 失敗(reader),不重試"])
        self.assertEqual(self.login_fault.read_text(), "1704128400")
        self.err.assert_not_called()

    def test_login_recovery_before_refreshdone(self):
        self.login_fault.write_text("1704128400")

        def listen(sync):
            self.pending_entry(sync, "student", self.key)
            sync.syncrepl_refreshdone()

        def recovery(host, message):
            self.assertFalse(self.login_fault.exists())
            self.assertEqual(self.events, ["login"])

        self.err.side_effect = recovery
        with patch("welcome.listen", listen):
            self.assertEqual(welcome.daemon(), 0)
        self.err.assert_called_once_with("log.invalid", LOGIN_RECOVERY)
        self.assertFalse(self.login_fault.exists())
        self.assertEqual(self.events, ["login", "login", ("create", "student"), ("mail", "student@example.org")])
        self.assertEqual(json.loads(self.state.read_text()), {self.key: True})

    def test_login_recovery_without_pending_accounts(self):
        self.login_fault.write_text("1704128400")
        self.automatic(0)
        self.assertEqual(self.events, ["login"])
        self.err.assert_called_once_with("log.invalid", LOGIN_RECOVERY)
        self.assertFalse(self.login_fault.exists())

    def test_corrupt_login_fault_uses_mtime(self):
        self.login_fault.write_bytes(b"\xff")
        os.utime(self.login_fault, (1704128400, 1704128400))
        self.automatic(0)
        self.err.assert_called_once_with("log.invalid", LOGIN_RECOVERY)
        self.assertFalse(self.login_fault.exists())

    def test_login_transport_failure_is_mail_fault(self):
        self.login_reply = subprocess.CalledProcessError(7, "curl")
        self.automatic(2)
        self.assertEqual(self.events, ["login", "login"])
        self.assert_fault()
        self.assertFalse(self.login_fault.exists())

    def test_invalid_login_answers_are_mail_faults(self):
        for reply in ("<html>Bad Gateway</html>", ""):
            with self.subTest(reply=reply), contextlib.redirect_stderr(io.StringIO()) as err:
                self.login_reply = reply
                self.automatic()
                self.assertEqual(err.getvalue().splitlines(), ["ShareLinkError: 登入 NAS 失敗(reader),不重試"])
                self.assert_fault()
                self.assertFalse(self.login_fault.exists())
                (self.directory / "fault-mail").unlink()
                self.err.reset_mock()

    def test_two_step_login_is_login_fault(self):
        self.login_reply = "<QDocRoot><need_2sv>1</need_2sv></QDocRoot>"
        self.automatic(2)
        self.assertEqual(self.events, ["login"])
        self.err.assert_called_once_with("log.invalid", LOGIN_FAILURE)
        self.assertEqual(self.login_fault.read_text(), "1704132000")
        self.assertFalse((self.directory / "fault-mail").exists())
        self.assertEqual(json.loads(self.state.read_text()), {})

    def test_login_probe_transport_failure_retries_same_round(self):
        self.login_fault.write_text("1704128400")
        success = self.login_reply
        self.login_reply = subprocess.CalledProcessError(7, "curl")

        def listen(sync):
            for _ in range(2):
                self.pending_entry(sync, "student", self.key)
            self.assert_fault()
            self.assertEqual(self.login_fault.read_text(), "1704128400")
            self.login_reply = success
            self.pending_entry(sync, "student", self.key)
            self.assertEqual((self.directory / "fault-mail").read_text(), "mail")
            sync.syncrepl_refreshdone()

        with patch("welcome.listen", listen), contextlib.redirect_stderr(io.StringIO()) as err:
            self.assertEqual(welcome.daemon(), 0)
        self.assertEqual(err.getvalue().splitlines(), ["ShareLinkError: 登入 NAS 失敗(reader),不重試"] * 2)
        self.assertEqual(self.err.call_args_list, [call("log.invalid", "Welcome mail delivery failed."),
                                                   call("log.invalid", LOGIN_RECOVERY),
                                                   call("log.invalid", "Welcome mail delivery recovered at "
                                                        "2024-01-02 02:00 (failing since 2024-01-02 02:00).")])
        self.assertEqual(self.events, ["login"] * 4 + [("create", "student"), ("mail", "student@example.org")])
        self.assertFalse(self.login_fault.exists())
        self.assertFalse((self.directory / "fault-mail").exists())
        self.assertEqual(json.loads(self.state.read_text()), {self.key: True})

    def test_probe_transport_failure_at_refreshdone_continues(self):
        self.login_fault.write_text("1704128400")
        success = self.login_reply
        self.login_reply = subprocess.CalledProcessError(7, "curl")

        def listen(sync):
            sync.syncrepl_refreshdone()
            self.err.assert_not_called()
            self.assertEqual(self.login_fault.read_text(), "1704128400")
            self.login_reply = success
            self.pending_entry(sync, "student", self.key)

        with patch("welcome.listen", listen), contextlib.redirect_stderr(io.StringIO()) as err:
            self.assertEqual(welcome.daemon(), 0)
        self.assertEqual(err.getvalue().splitlines(), ["ShareLinkError: 登入 NAS 失敗(reader),不重試"])
        self.err.assert_called_once_with("log.invalid", LOGIN_RECOVERY)
        self.assertEqual(self.events, ["login"] * 3 + [("create", "student"), ("mail", "student@example.org")])

    def test_manual_refused_login_stops(self):
        self.login_reply = REFUSED
        self.assertEqual(self.manual("student", "next"), 1)
        self.assertEqual(self.events, ["login"])
        self.assertEqual(self.stderr.getvalue().splitlines(),
                         ["student: mail delivery failed.", "ShareLoginError: 登入 NAS 失敗(reader),不重試"])
        self.assertFalse(self.login_fault.exists())
        self.err.assert_not_called()

    def test_create_failure_does_not_stop_daemon(self):
        self.fail_create = True
        with contextlib.redirect_stderr(io.StringIO()) as err:
            self.automatic(2)
        self.assertEqual(self.events.count(("create", "student")), 2)
        self.smtp.assert_not_called()
        self.assert_fault()
        self.assertEqual(err.getvalue().splitlines(), ["ShareLinkError: 建立分享連結失敗"] * 2)
        self.assertEqual(json.loads(self.pending.read_text()), dict(user="reader", path=FOLDER, ssids=[OLD]))

    def test_smtp_failure_revokes(self):
        self.client.send_message.side_effect = smtplib.SMTPException()
        self.automatic()
        self.assert_fault()
        self.assertTrue(self.events)
        self.assertEqual(self.events[-1], ("delete", f"{1:032x}"))
        self.assertEqual(self.links, {OLD: FOLDER, OTHER: "/elsewhere"})
        self.assertFalse(self.pending.exists())

    def test_unconfirmed_revoke_blocks_retry_until_clean(self):
        self.fail_delete = True
        self.client.send_message.side_effect = smtplib.SMTPException()
        with contextlib.redirect_stderr(io.StringIO()) as err:
            self.automatic()
        self.assert_fault()
        self.assertEqual(err.getvalue(), f"ShareLinkError: 刪除後連結還在 {1:032x}\n")
        self.assertTrue(self.pending.exists())
        snapshot = self.pending.read_bytes()
        self.client.send_message.side_effect = self.sent
        self.automatic()
        self.assertEqual(self.pending.read_bytes(), snapshot)
        self.assert_fault()
        self.assertEqual(len(self.codes), 1)
        self.client.send_message.assert_called_once()
        self.fail_delete = False
        self.automatic()
        self.assertEqual(self.events[-3:], [("delete", f"{1:032x}"), ("create", "student"),
                                           ("mail", "s@example.org")])
        self.assertFalse(self.pending.exists())
        self.assertNotEqual(*self.codes)
        self.assertFalse((self.directory / "fault-mail").exists())

    def test_crash_then_manual_recovery(self):
        self.smtp.side_effect = KeyboardInterrupt()
        with self.assertRaises(KeyboardInterrupt):
            self.automatic()
        self.assertTrue(self.pending.exists())
        self.assertEqual(json.loads(self.pending.read_text()), dict(user="reader", path=FOLDER, ssids=[OLD]))
        self.assertEqual(json.loads(self.state.read_text()), {})
        self.links["c" * 32] = FOLDER
        self.links["d" * 32] = "/elsewhere"
        self.smtp.side_effect = None
        self.assertEqual(self.manual("student"), 0)
        self.assertCountEqual([event for event in self.events if event[0] == "delete"],
                              [("delete", f"{1:032x}"), ("delete", "c" * 32)])
        self.assertEqual(self.events[-2:], [("create", "student"), ("mail", "student@example.org")])
        self.assertEqual(set(self.links), {OLD, OTHER, "d" * 32, f"{2:032x}"})
        self.assertFalse(self.pending.exists())
        self.assertEqual(json.loads(self.state.read_text()), {self.key: True})

    def test_recovery_uses_recorded_path(self):
        orphan = "c" * 32
        self.links[orphan] = "/elsewhere"
        self.pending.write_text(json.dumps(dict(user="reader", path="/elsewhere", ssids=[OTHER])))
        self.automatic()
        self.assertEqual([e for e in self.events if e != "login"],
                         [("delete", orphan), ("create", "student"), ("mail", "s@example.org")])
        self.assertEqual(self.links, {OLD: FOLDER, OTHER: "/elsewhere", f"{1:032x}": FOLDER})
        self.assertEqual(self.snapshots, [dict(user="reader", path=FOLDER, ssids=[OLD])])
        self.assertFalse(self.pending.exists())

    def assert_pending_blocked(self, raw):
        self.events.clear()
        self.smtp.reset_mock()
        self.links = {OLD: FOLDER, OTHER: "/elsewhere"}
        self.pending.write_text(raw)
        with welcome.state_lock(self.directory):
            with self.assertRaises(welcome.ShareLinkError):
                welcome.mailer()("s@example.org", "student", "student")
        self.assertEqual(self.pending.read_text(), raw)
        self.assertEqual([e for e in self.events if e != "login"], [])
        self.smtp.assert_not_called()

    def test_changed_user_blocks_recovery(self):
        self.assert_pending_blocked(json.dumps(dict(user="previous", path=FOLDER, ssids=[])))
        self.automatic()
        self.assert_fault()
        self.smtp.assert_not_called()

    def test_invalid_pending_blocks_delivery(self):
        valid = dict(user="reader", path=FOLDER, ssids=[OLD])
        invalid = [None, [], [OLD], {}, dict(valid, extra=True), dict(valid, user=1),
                   dict(valid, path=None), dict(valid, path=""), dict(valid, ssids=OLD),
                   dict(valid, ssids=[None]), dict(valid, ssids=[OLD, "bad"])]
        invalid.extend({k: v for k, v in valid.items() if k != missing} for missing in valid)
        for raw in ["{", *map(json.dumps, invalid)]:
            with self.subTest(raw=raw):
                self.assert_pending_blocked(raw)

    def test_ssids_validates_filenames_after_last_page(self):
        links = welcome.ShareLinks(self.directory / "share-links.tsv", "welcome-mail", "log.invalid")
        rows = [dict(ssid=f"{i:032x}", filename=FOLDER) for i in range(100)]
        for fields in ({}, dict(filename=None), dict(filename=""), dict(filename=1)):
            with self.subTest(fields=fields):
                pages = [dict(total=101, datas=[dict(ssid=OLD, **fields), *rows[:-1]]),
                         dict(total=101, datas=rows[-1:])]
                with patch.object(links, "_request", side_effect=list(map(json.dumps, pages))) as request:
                    with self.assertRaises(welcome.ShareLinkError):
                        links.ssids(FOLDER)
                    self.assertEqual(request.call_count, 2)

    def test_cli_list_and_revoke_ignore_missing_filename(self):
        links = welcome.ShareLinks(self.directory / "share-links.tsv", "welcome-mail", "log.invalid")
        page = dict(total=2, datas=[dict(ssid=OLD, filename=FOLDER, expire_time=123), dict(ssid=OTHER)])
        with patch.object(links, "_request", return_value=json.dumps(page)), \
                patch.object(links, "_revoke", return_value=("ok", "ok")) as revoke:
            links.list_or_revoke("list", "", FOLDER)
            links.list_or_revoke("revoke", OLD, FOLDER)
        revoke.assert_called_once_with(OLD, "", 123)
        self.assertEqual(self.output.getvalue(), f"{OLD}\t123\t\nok\t{OLD}\t123\t\tok\n")

    def test_manual_failure_continues(self):
        self.client.send_message.side_effect = [smtplib.SMTPException(), {}]
        self.assertEqual(self.manual("student", "next"), 1)
        self.assertEqual(self.stderr.getvalue(), "student: mail delivery failed.\n")
        self.assertNotIn(self.key, json.loads(self.state.read_text()))
        self.assertEqual(len(json.loads(self.state.read_text())), 1)
        self.assertEqual([e for e in self.events if e != "login"],
                         [("create", "student"), ("delete", f"{1:032x}"), ("create", "next")])
        self.assertFalse(self.pending.exists())

    def test_manual_link_failure(self):
        self.fail_create = True
        self.assertEqual(self.manual("student", "next"), 1)
        self.assertEqual(self.stderr.getvalue().splitlines(),
                         ["student: mail delivery failed.", "ShareLinkError: 建立分享連結失敗",
                          "next: mail delivery failed.", "ShareLinkError: 建立分享連結失敗"])
        self.assertEqual([e for e in self.events if e != "login"],
                         [("create", "student"), ("create", "next")])
        self.smtp.assert_not_called()
        self.assertEqual(json.loads(self.state.read_text()), {})

    def test_dry_run_ignores_pending_and_missing_state(self):
        self.pending.write_text("{")
        self.state.unlink()
        self.assertEqual(self.manual("student", dry_run=True), 0)
        self.assertEqual(self.events, [])
        self.smtp.assert_not_called()
        self.assertEqual(list(self.directory.iterdir()), [self.pending])
        self.assertEqual(self.pending.read_text(), "{")

    def test_library_errors(self):
        self.assertTrue((Path(__file__).resolve().parents[2] / "radius/share_link.py").is_file(),
                        "Missing shared share_link.py")
        from share_link import ShareLinkError

        for error in (subprocess.CalledProcessError(1, "curl"), FileNotFoundError(), "{", {}):
            with self.subTest(error=error):
                self.list_error = error
                with self.assertRaises(ShareLinkError):
                    with welcome.state_lock(self.directory):
                        welcome.mailer()("s@example.org", "student", "student")
        self.smtp.assert_not_called()
