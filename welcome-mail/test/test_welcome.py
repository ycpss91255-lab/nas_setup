import contextlib
import io
import json
import os
import re
import secrets
import socket
import smtplib
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, call, patch
from uuid import uuid4



def entry(consumer, key, mail=None, uid="student", cn=None):
    attrs = {"uid": [uid.encode()]}
    if mail is not None:
        attrs["mail"] = [mail.encode()]
    if cn is not None:
        attrs["cn"] = [cn.encode()]
    consumer.syncrepl_entry(f"uid={uid},ou=people", attrs, key)


class WelcomeTest(unittest.TestCase):
    def setUp(self):
        import welcome

        self.app = welcome
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.directory = Path(tmp.name)
        self.state = self.directory / "notified.json"
        self.key = str(uuid4())
        self.address = f"student-{uuid4().hex[:8]}@example.com"
        self.send = Mock()
        self.error = Mock()

    def keys(self):
        data = json.loads(self.state.read_text())
        self.assertIsInstance(data, dict)
        return set(data)

    def consume(self, listen):
        return self.app.run(state_dir=self.directory, listen=listen, send=self.send,
                           report_err=self.error, sleep=Mock(), max_attempts=3)

    def test_baseline_marks_all_existing_accounts_at_refresh_done(self):
        other = str(uuid4())
        empty = str(uuid4())

        def initial(sync):
            entry(sync, self.key, self.address)
            entry(sync, empty, "")
            entry(sync, other, uid="other")
            self.assertFalse(self.state.exists())
            sync.syncrepl_refreshdone()
            self.assertEqual(self.keys(), {self.key, empty, other})
            entry(sync, other, self.address, uid="other")
            entry(sync, empty, self.address)
            self.send.assert_not_called()
            self.assertEqual(self.keys(), {self.key, empty, other})

        self.assertEqual(self.consume(initial), 0)
        self.error.assert_not_called()

    def test_mail_fault_survives_resync_until_delivery(self):
        self.state.write_text("{}")
        self.send.side_effect = smtplib.SMTPException()

        def listen(sync):
            sync.syncrepl_refreshdone()
            entry(sync, self.key, self.address)

        for _ in range(3):
            self.consume(listen)
        self.error.assert_called_once()
        self.assertEqual((self.directory / "fault-mail").read_text(), "mail")
        self.assertFalse((self.directory / "fault").exists())

    def test_fail_succeed_fail_reports_twice(self):
        self.state.write_text("{}")

        def listen(sync):
            sync.syncrepl_refreshdone()
            self.send.side_effect = smtplib.SMTPException()
            entry(sync, str(uuid4()), self.address)
            self.send.side_effect = None
            entry(sync, str(uuid4()), self.address)
            self.assertFalse((self.directory / "fault-mail").exists())
            self.send.side_effect = smtplib.SMTPException()
            entry(sync, str(uuid4()), self.address)

        self.consume(listen)
        self.assertEqual(self.error.call_count, 2)

    def test_mail_fault_survives_other_fault_recovery(self):
        from ldap import SERVER_DOWN

        self.state.write_text("{}")
        self.send.side_effect = smtplib.SMTPException()

        def failing_mail(sync):
            sync.syncrepl_refreshdone()
            entry(sync, str(uuid4()), self.address)

        self.consume(failing_mail)
        self.assertEqual(self.consume(Mock(side_effect=SERVER_DOWN())), 1)
        self.assertEqual(self.error.call_count, 2)
        self.consume(lambda sync: sync.syncrepl_refreshdone())
        self.assertFalse((self.directory / "fault").exists())
        self.assertEqual((self.directory / "fault-mail").read_text(), "mail")
        self.consume(failing_mail)
        self.assertEqual(self.error.call_count, 2)

    def test_delivery_success_keeps_other_fault(self):
        from ldap import SERVER_DOWN

        self.state.write_text("{}")
        down = Mock(side_effect=SERVER_DOWN())
        self.assertEqual(self.consume(down), 1)
        self.error.assert_called_once()

        def deliver_then_drop(sync):
            entry(sync, self.key, self.address)
            raise SERVER_DOWN()

        self.assertEqual(self.consume(deliver_then_drop), 1)
        self.send.assert_called_once()
        self.assertEqual((self.directory / "fault").read_text(), "ldap")
        self.error.assert_called_once()

    def test_other_error_during_mail_fault_is_reported(self):
        self.state.write_text("{}")
        self.send.side_effect = smtplib.SMTPException()

        def listen(sync):
            sync.syncrepl_refreshdone()
            entry(sync, self.key, self.address)
            raise RuntimeError()

        self.assertNotEqual(self.consume(listen), 0)
        self.assertEqual(self.error.call_count, 2)

    def test_unwritable_fault_backs_off_and_remembers_kind(self):
        crash = Mock(side_effect=RuntimeError())
        with patch.object(Path, "write_text", side_effect=OSError()):
            for _ in range(2):
                sleep = Mock(side_effect=[None, AssertionError("repeated backoff")])
                self.assertEqual(self.app.run(state_dir=self.directory, listen=crash,
                                              send=self.send, report_err=self.error,
                                              sleep=sleep, max_attempts=3), 1)
                self.error.assert_called_once()
                if crash.call_count == 1:
                    sleep.assert_called_once_with(3600)
        self.assertEqual(crash.call_count, 2)

    def test_read_only_state_dir_reports_once_and_backs_off(self):
        self.state.write_text("{}")
        self.directory.chmod(0o555)
        self.addCleanup(self.directory.chmod, 0o755)
        if os.geteuid() == 0:
            os.seteuid(65534)
            self.addCleanup(os.seteuid, 0)
        sleeps = []
        for _ in range(2):
            sleep = Mock()
            self.assertEqual(self.app.run(state_dir=self.directory,
                                          listen=lambda sync: sync.syncrepl_refreshdone(),
                                          send=self.send, report_err=self.error,
                                          sleep=sleep, max_attempts=3), 1)
            self.error.assert_called_once_with(self.app.STATE_ERROR)
            sleeps.append(sleep.call_args_list)
        self.assertEqual(sleeps, [[call(3600)], []])
        self.app._unwritten_faults.clear()
        sleep = Mock()
        self.assertEqual(self.app.run(state_dir=self.directory,
                                      listen=lambda sync: sync.syncrepl_refreshdone(),
                                      send=self.send, report_err=self.error,
                                      sleep=sleep, max_attempts=3), 1)
        self.assertEqual(self.error.call_count, 2)
        sleep.assert_called_once_with(3600)
        self.assertEqual(self.state.read_text(), "{}")
        self.assertFalse((self.directory / "fault").exists())

    def test_read_only_state_dir_does_not_resend_pending_account(self):
        for existing_fault in (None, "state"):
            with self.subTest(existing_fault=existing_fault):
                self.directory.chmod(0o755)
                self.state.write_text("{}")
                fault = self.directory / "fault"
                fault.unlink(missing_ok=True)
                if existing_fault:
                    fault.write_text(existing_fault)
                send = Mock()
                self.directory.chmod(0o555)
                self.addCleanup(self.directory.chmod, 0o755)
                if os.geteuid() == 0:
                    os.seteuid(65534)

                def listen(sync):
                    entry(sync, self.key, self.address)
                    sync.syncrepl_refreshdone()

                try:
                    for _ in range(3):
                        self.app._unwritten_faults.clear()
                        self.assertEqual(self.app.run(state_dir=self.directory, listen=listen,
                                                      send=send, report_err=self.error,
                                                      sleep=Mock(), max_attempts=3), 1)
                finally:
                    if os.getuid() == 0:
                        os.seteuid(0)
                    self.app._unwritten_faults.clear()
                self.assertLessEqual(send.call_count, 1)
                self.assertEqual(self.state.read_text(), "{}")

    def test_corrupt_state_at_refresh_done(self):
        self.state.write_text("{}")
        fault = self.directory / "fault"
        fault.write_text("ldap")

        def listen(sync):
            self.state.write_bytes(b"{")
            sync.syncrepl_refreshdone()

        self.error.side_effect = lambda message: self.assertEqual(fault.read_text(), "ldap")
        self.assertEqual(self.consume(listen), 1)
        self.assertEqual(self.state.read_bytes(), b"{")
        self.error.assert_called_once_with(self.app.STATE_ERROR)
        self.assertTrue(fault.exists())

    def test_refresh_save_failure_preserves_fault(self):
        self.state.write_text("{}")
        fault = self.directory / "fault"
        fault.write_text("ldap")
        sync = self.app.Consumer(self.directory, self.send, self.error)
        with patch.object(sync, "save", side_effect=OSError()):
            with self.assertRaises(OSError):
                sync.syncrepl_refreshdone()
        self.assertEqual(fault.read_text(), "ldap")

    def test_state_corrupted_while_running_stops_without_sending(self):
        self.state.write_text("{}")

        def listen(sync):
            sync.syncrepl_refreshdone()
            entry(sync, str(uuid4()))
            self.state.write_text("{")
            entry(sync, self.key, self.address)

        self.assertNotEqual(self.consume(listen), 0)
        self.send.assert_not_called()
        self.assertEqual(self.state.read_text(), "{")
        self.error.assert_called_once_with(self.app.STATE_ERROR)

    def test_empty_baseline_then_mail_added(self):
        def listen(sync):
            sync.syncrepl_refreshdone()
            self.assertEqual(self.keys(), set())
            entry(sync, self.key)
            entry(sync, self.key, "")
            self.send.assert_not_called()
            self.assertEqual(self.keys(), set())
            entry(sync, self.key, self.address)
            self.send.assert_called_once_with(self.address, "student", "student")
            self.assertEqual(self.keys(), {self.key})

        self.assertEqual(self.consume(listen), 0)

    def test_refresh_replay_and_uid_reuse(self):
        self.state.write_text("{}")
        new = str(uuid4())

        def listen(sync):
            entry(sync, self.key, self.address, cn="小明")
            sync.syncrepl_refreshdone()
            entry(sync, self.key, self.address, uid="renamed")

        self.assertEqual(self.consume(listen), 0)
        self.assertEqual(self.consume(listen), 0)
        self.send.assert_called_once_with(self.address, "student", "小明")
        self.assertEqual(self.consume(lambda sync: entry(sync, new, self.address)), 0)
        self.assertEqual(self.send.call_count, 2)
        self.assertEqual(self.keys(), {self.key, new})

    def test_atomic_replace_after_delivery(self):
        self.state.write_text("{}")
        original = self.state.stat().st_ino

        def deliver(*args):
            self.assertEqual(self.keys(), set())

        self.send.side_effect = deliver
        with self.state.open() as previous:
            self.assertEqual(self.consume(lambda sync: entry(sync, self.key, self.address)), 0)
            self.send.assert_called_once()
            self.assertEqual(json.load(previous), {})
            self.assertNotEqual(self.state.stat().st_ino, original)
        self.assertEqual(self.keys(), {self.key})

    def test_failed_delivery_can_retry(self):
        self.state.write_text("{}")
        self.send.side_effect = smtplib.SMTPException()

        def listen(sync):
            sync.syncrepl_refreshdone()
            entry(sync, self.key, self.address)

        self.consume(listen)
        self.send.assert_called_once()
        self.assertEqual(self.keys(), set())
        self.send.side_effect = None
        self.assertEqual(self.consume(listen), 0)
        self.assertEqual(self.send.call_count, 2)
        self.assertEqual(self.keys(), {self.key})

    def test_corrupt_state_stops_before_listening(self):
        self.state.write_text("{")
        listen = Mock()
        self.assertNotEqual(self.consume(listen), 0)
        listen.assert_not_called()
        self.send.assert_not_called()
        self.error.assert_called_once()
        self.assertRegex(self.error.call_args.args[0], r"^[A-Z][A-Za-z ,'-]*\.$")
        self.assertEqual(self.state.read_text(), "{")

    def test_corrupt_state_restarted_many_times_reports_once(self):
        self.state.write_text("{")
        for _ in range(5):
            self.assertNotEqual(self.consume(Mock()), 0)
        self.error.assert_called_once()
        self.state.write_text("{}")
        self.assertEqual(self.consume(lambda sync: sync.syncrepl_refreshdone()), 0)
        self.state.write_text("{")
        self.assertNotEqual(self.consume(Mock()), 0)
        self.assertEqual(self.error.call_count, 2)

    def test_state_content_is_validated(self):
        for content in ('{"bad": false}', '[]', json.dumps({self.key: 1}), json.dumps({self.key.upper(): True})):
            self.state.write_text(content)
            (self.directory / "fault").unlink(missing_ok=True)
            listen = Mock()
            self.assertNotEqual(self.consume(listen), 0)
            listen.assert_not_called()
            with self.assertRaises(ValueError):
                self.app.load_state(self.state)
        self.send.assert_not_called()
        self.state.write_text(json.dumps({self.key: True}))
        self.assertEqual(self.app.load_state(self.state), {self.key: True})

    def test_repeated_disconnects_each_reconnect_no_err(self):
        from ldap import SERVER_DOWN

        calls = []

        def listen(sync):
            calls.append(1)
            sync.syncrepl_refreshdone()
            if len(calls) < 6:
                raise SERVER_DOWN()

        self.state.write_text("{}")
        self.assertEqual(self.consume(listen), 0)
        self.assertEqual(len(calls), 6)
        self.error.assert_not_called()

    def test_delivery_failures_report_once(self):
        self.state.write_text("{}")
        self.send.side_effect = smtplib.SMTPException()

        def listen(sync):
            sync.syncrepl_refreshdone()
            entry(sync, self.key, self.address)
            entry(sync, str(uuid4()), self.address)

        self.assertEqual(self.consume(listen), 0)
        self.assertEqual(self.send.call_count, 2)
        self.error.assert_called_once()
        self.assertRegex(self.error.call_args.args[0], r"^[A-Z][A-Za-z ,'-]*\.$")

    def test_fatal_exception(self):
        crash = Mock(side_effect=RuntimeError())
        for _ in range(3):
            self.assertNotEqual(self.consume(crash), 0)
        self.error.assert_called_once()
        self.assertRegex(self.error.call_args.args[0], r"^[A-Z][A-Za-z ,'-]*\.$")

    def test_all_err_messages_are_english_and_report_passes_through(self):
        from ldap import SERVER_DOWN

        self.state.write_text("{")
        self.consume(Mock())
        (self.directory / "fault").unlink()
        self.state.write_text("{}")
        self.consume(Mock(side_effect=SERVER_DOWN()))
        (self.directory / "fault").unlink()
        self.consume(Mock(side_effect=RuntimeError()))
        self.assertEqual(self.error.call_count, 3)
        for call in self.error.call_args_list:
            self.assertRegex(call.args[0], r"^[A-Z][A-Za-z ,'-]*\.$")
        with patch.dict("os.environ", {"SYSLOG_HOST": "h"}), patch.object(self.app, "syslog_err") as err:
            for call in self.error.call_args_list:
                self.app.report(call.args[0])
        self.assertEqual([c.args[1] for c in err.call_args_list],
                         [c.args[0] for c in self.error.call_args_list])

    def test_listen_binds_reader_with_ca_and_persist(self):
        import ldap
        from ldap.ldapobject import SimpleLDAPObject
        from ldap.syncrepl import SyncreplConsumer

        base = f"dc={uuid4().hex}"
        user = f"u{uuid4().hex[:8]}"
        opts = {}
        with patch.dict("os.environ", {"LDAP_BASE": base, "LDAP_URI": "ldaps://x",
                                       "LDAP_BIND_USER": user}), \
                patch.object(SimpleLDAPObject, "__init__", return_value=None), \
                patch.object(SimpleLDAPObject, "set_option", lambda self, k, v: opts.__setitem__(k, v)), \
                patch.object(SimpleLDAPObject, "simple_bind_s") as bind, \
                patch.object(SimpleLDAPObject, "unbind_s"), \
                patch.object(SyncreplConsumer, "syncrepl_search", return_value=1) as search, \
                patch.object(SyncreplConsumer, "syncrepl_poll", return_value=False), \
                patch("pathlib.Path.read_text", return_value="pw\n"):
            with self.assertRaises(ldap.SERVER_DOWN):
                self.app.listen(Mock())
        bind.assert_called_once_with(f"uid={user},ou=people,{base}", "pw")
        self.assertEqual(opts[ldap.OPT_X_TLS_CACERTFILE], "/run/ldap-ca.pem")
        self.assertEqual(opts[ldap.OPT_X_TLS_REQUIRE_CERT], ldap.OPT_X_TLS_DEMAND)
        self.assertEqual(search.call_args.args[0], f"ou=people,{base}")
        self.assertEqual(search.call_args.kwargs["mode"], "refreshAndPersist")
        self.assertIn("mail", search.call_args.kwargs["attrlist"])


    def test_outage_survives_three_runs(self):
        from ldap import SERVER_DOWN

        down = Mock(side_effect=SERVER_DOWN())
        for attempt in range(1, 4):
            self.assertEqual(self.consume(down), 1)
            self.assertEqual(down.call_count, 3 * attempt)
            self.error.assert_called_once()

    def test_outage_recurs_after_successful_refresh(self):
        from ldap import SERVER_DOWN

        down = Mock(side_effect=SERVER_DOWN())
        self.state.write_text("{}")
        sleep = Mock()
        self.assertNotEqual(self.app.run(state_dir=self.directory, listen=down,
                                        send=self.send, report_err=self.error,
                                        sleep=sleep, max_attempts=3), 0)
        self.assertEqual(down.call_count, 3)
        first, second = sleep.call_args_list
        self.assertGreater(first.args[0], 0)
        self.assertGreater(second.args[0], first.args[0])
        self.error.assert_called_once()
        fault = self.directory / "fault"
        self.assertEqual(fault.read_text(), "ldap")
        original = self.state.stat().st_ino
        with self.state.open():
            self.assertEqual(self.consume(lambda sync: sync.syncrepl_refreshdone()), 0)
            self.assertNotEqual(self.state.stat().st_ino, original)
        self.assertFalse(fault.exists())
        self.assertEqual(self.consume(down), 1)
        self.assertEqual(down.call_count, 6)
        self.assertEqual(self.error.call_count, 2)

    def test_interrupted_first_refresh_restarts_without_sending(self):
        from ldap import SERVER_DOWN

        current = str(uuid4())

        def listen(sync):
            if attempts.call_count == 1:
                entry(sync, self.key, self.address)
                raise SERVER_DOWN()
            entry(sync, current, self.address)
            sync.syncrepl_refreshdone()

        attempts = Mock(side_effect=listen)
        self.assertEqual(self.consume(attempts), 0)
        self.assertEqual(self.keys(), {current})
        self.send.assert_not_called()
        self.error.assert_not_called()

    def test_template_and_smtps(self):
        url = f"https://{uuid4().hex}"
        sender = f"s{uuid4().hex}@example.com"
        sender_file = self.directory / "mail-sender"
        sender_file.write_text(sender + "\n")
        secret = secrets.token_hex(8)
        path = self.directory / "mail-app-pw"
        path.write_text(secret)
        template = Path(__file__).resolve().parents[1] / "template.txt"
        subject = "實驗室帳號已建立"
        self.assertEqual(template.read_text().splitlines()[0], subject)
        output = io.StringIO()
        with patch("smtplib.SMTP_SSL") as smtp, contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
            client = smtp.return_value.__enter__.return_value
            client.send_message.return_value = {}
            self.app.send_mail(self.address, "student", "小明", nas_url=url,
                              sender_file=sender_file, password_file=path, template=template)
        self.assertNotIn(secret, output.getvalue())
        smtp.assert_called_once()
        self.assertEqual(smtp.call_args.args[:2], ("smtp.gmail.com", 465))
        client.login.assert_called_once_with(sender, secret)
        client.send_message.assert_called_once()
        message = client.send_message.call_args.args[0]
        self.assertEqual(message["From"], sender)
        self.assertEqual(message["To"], self.address)
        self.assertEqual(message["Subject"], subject)
        lines = message.get_content().splitlines()
        self.assertEqual(lines[0], "小明 你好：")
        self.assertIn("帳號：student", lines)
        self.assertIn(url, lines)
        self.assertEqual(lines[-1], "這封信由系統自動寄出，請不要直接回覆。")
        self.assertFalse(message.is_multipart())
        self.assertEqual(message.get_content_type(), "text/plain")

    def guide(self, site):
        sender_file = self.directory / "mail-sender"
        sender_file.write_text("sender@example.com\n")
        password_file = self.directory / "mail-app-pw"
        password_file.write_text("pw")
        template = Path(__file__).resolve().parents[1] / "template.txt"
        with patch("smtplib.SMTP_SSL") as smtp:
            client = smtp.return_value.__enter__.return_value
            client.send_message.return_value = {}
            self.app.send_mail(self.address, "student", "小明", nas_url="https://nas.example.com",
                               sender_file=sender_file, password_file=password_file,
                               template=template, site=site)
        message = client.send_message.call_args.args[0]
        self.assertFalse(message.is_multipart())
        return message.get_content()

    def full_site(self):
        return {"smb_host": "nas.example.com", "resource_dir": "lab-share/resources",
                "wifi_ssid": "Example-WiFi", "ssh_prefix": "lab",
                "admin_contact": "admin@example.com"}

    def assert_clean(self, body):
        for text in ("{", "}", "None", "\\\\\\", "smb:///", "\n\n\n"):
            self.assertNotIn(text, body)
        lines = body.splitlines()
        self.assertEqual(lines[-1], "這封信由系統自動寄出，請不要直接回覆。")
        for index, line in enumerate(lines):
            if line.startswith("【"):
                self.assertTrue(lines[index + 1].strip(), line)
                self.assertFalse(lines[index + 1].startswith("【"), line)
            if line.rstrip().endswith("：") or line.rstrip().endswith(":"):
                self.assertTrue(index + 1 < len(lines) and lines[index + 1].strip(), line)

    def test_guide_has_all_sections_in_order(self):
        body = self.guide(self.full_site())
        self.assert_clean(body)
        lines = body.splitlines()
        headings = ["【帳號與第一次登入】", "【連上實驗室 Wi-Fi】", "【連 NAS】",
                    "【SSH 連實驗室主機】", "【有問題找誰】"]
        positions = [lines.index(heading) for heading in headings]
        self.assertEqual(positions, sorted(positions))
        self.assertIn("帳號：student", lines)
        self.assertIn("https://nas.example.com", lines)
        self.assertIn("\\\\nas.example.com\\", lines)
        self.assertEqual(lines.count("smb://nas.example.com/"), 2)
        self.assertIn("sh install.sh", lines)
        self.assertIn("powershell -ExecutionPolicy Bypass -File install.ps1", lines)
        self.assertIn("ssh lab.<主機名稱>", lines)
        self.assertIn("bash wifi-setup-linux.sh", lines)
        self.assertIn("wifi-windows.cmd", body)
        self.assertIn(".mobileconfig", body)
        self.assertIn("Example-WiFi", body)
        self.assertIn("lab-share/resources/ssh", body)
        self.assertIn("admin@example.com", body)
        self.assertIn("企業級", body)
        self.assertIn("附件", body)
        account = body[body.index("【帳號與第一次登入】"):body.index("【連上實驗室 Wi-Fi】")]
        self.assertIn("實驗室網路", account)
        self.assertIn("Wi-Fi 密碼", account)
        wifi = body[body.index("【連上實驗室 Wi-Fi】"):body.index("【連 NAS】")]
        self.assertIn("管理者", wifi)
        for folder in ("Windows", "macOS與iPhone", "Linux", "Android"):
            self.assertIn(f"{folder} 資料夾", wifi)
        self.assertIn("WPA2-Enterprise", wifi)
        self.assertIn("不廣播", wifi)
        self.assertIn("Windows 用 wifi-ca.crt", wifi)
        self.assertIn("Android、Linux 用 wifi-ca.pem", wifi)
        ssh = body[body.index("【SSH 連實驗室主機】"):body.index("【有問題找誰】")]
        self.assertIn("權限", ssh)
        self.assertIn("找管理者", ssh)

    def test_guide_omits_unset_values(self):
        markers = {"smb_host": ["smb://", "\\\\"],
                   "resource_dir": ["lab-share/resources", "【SSH 連實驗室主機】"],
                   "wifi_ssid": ["Example-WiFi"],
                   "ssh_prefix": ["lab.<主機名稱>", "【SSH 連實驗室主機】"],
                   "admin_contact": ["admin@example.com", "【有問題找誰】"]}
        for key, gone in markers.items():
            for empty in ("", "  ", None):
                with self.subTest(key=key, empty=empty):
                    site = self.full_site()
                    if empty is None:
                        del site[key]
                    else:
                        site[key] = empty
                    body = self.guide(site)
                    self.assert_clean(body)
                    for text in gone:
                        self.assertNotIn(text, body)
                    for heading in ("【帳號與第一次登入】", "【連上實驗室 Wi-Fi】", "【連 NAS】"):
                        self.assertIn(heading, body.splitlines())

    def test_guide_without_site_keeps_required_sections(self):
        for site in ({}, None):
            with self.subTest(site=site):
                body = self.guide(site)
                self.assert_clean(body)
                lines = body.splitlines()
                for heading in ("【帳號與第一次登入】", "【連上實驗室 Wi-Fi】", "【連 NAS】"):
                    self.assertIn(heading, lines)
                self.assertIn("帳號：student", lines)
                self.assertIn("https://nas.example.com", lines)
                for text in ("【SSH 連實驗室主機】", "【有問題找誰】", "smb://"):
                    self.assertNotIn(text, body)

    def test_mailer_reads_site_settings_from_environment(self):
        env = {"NAS_URL": "https://nas.example.com", "SMB_HOST": "nas.example.com",
               "RESOURCE_DIR": "lab-share/resources", "WIFI_SSID": "Example-WiFi",
               "SSH_PREFIX": "lab", "ADMIN_CONTACT": "admin@example.com"}
        with patch.dict("os.environ", env, clear=True):
            send = self.app.mailer()
        self.assertEqual(send.keywords["nas_url"], env["NAS_URL"])
        self.assertEqual(send.keywords["site"], self.full_site())
        with patch.dict("os.environ", {"NAS_URL": "https://nas.example.com"}, clear=True):
            send = self.app.mailer()
        self.assertEqual(set(send.keywords["site"].values()), {""})

    def test_readme_resource_dir_is_restricted(self):
        readme = (Path(__file__).resolve().parent.parent / "README.md").read_text()
        self.assertNotIn("public-share", readme)
        self.assertIn("--resource-dir lab-share/resources", readme)
        self.assertIn("一般使用者不能寫入", readme)

    def test_syslog_err_datagram(self):
        host = uuid4().hex
        message = "Welcome mail service cannot connect."
        with patch("socket.socket") as udp:
            self.app.syslog_err(host, message)
        udp.assert_called_once_with(socket.AF_INET, socket.SOCK_DGRAM)
        sendto = udp.return_value.__enter__.return_value.sendto
        sendto.assert_called_once()
        packet, destination = sendto.call_args.args
        self.assertEqual(destination, (host, 514))
        text = packet.decode()
        priority = re.match(r"^<(\d+)>", text)
        self.assertIsNotNone(priority)
        self.assertEqual(int(priority[1]) % 8, 3)
        self.assertTrue(text.endswith(message))
        self.assertEqual(len(text.splitlines()), 1)


class ManualSendTest(unittest.TestCase):
    def setUp(self):
        import welcome

        self.app = welcome
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.directory = Path(tmp.name)
        self.state = self.directory / "notified.json"
        self.send = Mock()
        self.accounts = {}
        self.out = io.StringIO()
        self.err = io.StringIO()

    def account(self, uid, mail=None, cn=None, name=None):
        key = str(uuid4())
        self.accounts[uid] = (key, mail or "", name or uid, cn or name or uid)
        return key

    def lookup(self, uid):
        return self.accounts.get(uid)

    def manual(self, uids, dry_run=False):
        return self.app.manual_send(uids, state_dir=self.directory, lookup=self.lookup,
                                    send=self.send, dry_run=dry_run, out=self.out, err=self.err)

    def keys(self):
        return set(json.loads(self.state.read_text()))

    def test_sends_to_already_notified_account_and_keeps_mail_fault(self):
        address = f"a{uuid4().hex[:8]}@example.com"
        key = self.account("alice", address, "小明")
        self.state.write_text(json.dumps({key: True}))
        (self.directory / "fault-mail").write_text("mail")
        self.assertEqual(self.manual(["alice"]), 0)
        self.send.assert_called_once_with(address, "alice", "小明")
        self.assertEqual(self.keys(), {key})
        self.assertEqual((self.directory / "fault-mail").read_text(), "mail")

    def test_uses_ldap_uid_and_sends_once_per_account(self):
        address = f"l{uuid4().hex[:8]}@example.com"
        key = self.account("Alice", address, name="alice")
        self.accounts["alice"] = self.accounts["Alice"]
        self.state.write_text("{}")
        self.assertEqual(self.manual(["Alice", "alice"]), 0)
        self.send.assert_called_once_with(address, "alice", "alice")
        self.assertEqual(self.keys(), {key})
        self.assertEqual(self.manual(["Alice", "alice"], dry_run=True), 0)
        self.assertEqual(self.out.getvalue().count(f"alice {address}"), 1)

    def test_dry_run_does_not_need_state(self):
        address = f"m{uuid4().hex[:8]}@example.com"
        self.account("mia", address)
        self.assertEqual(self.manual(["mia"], dry_run=True), 0)
        self.assertIn(f"mia {address}", self.out.getvalue())
        self.assertFalse(self.state.exists())

    def test_mail_fault_report_waits_outside_state_lock(self):
        import threading

        address = f"n{uuid4().hex[:8]}@example.com"
        manual_key = self.account("nina", address)
        self.state.write_text("{}")
        threads = []

        def report(message):
            thread = threading.Thread(target=self.manual, args=(["nina"],))
            thread.start()
            threads.append(thread)
            thread.join(5)
            self.assertFalse(thread.is_alive())

        consumer = self.app.Consumer(self.directory, Mock(side_effect=smtplib.SMTPException()),
                                     lambda kind, message: report(message))
        entry(consumer, str(uuid4()), f"o{uuid4().hex[:8]}@example.com")
        self.assertEqual(len(threads), 1)
        self.assertEqual(self.keys(), {manual_key})

    def test_records_new_account_after_delivery(self):
        address = f"b{uuid4().hex[:8]}@example.com"
        key = self.account("bob", address)
        self.state.write_text("{}")

        def deliver(*args):
            self.assertEqual(self.keys(), set())

        self.send.side_effect = deliver
        self.assertEqual(self.manual(["bob"]), 0)
        self.assertEqual(self.keys(), {key})

    def test_mixed_batch_skips_missing_mail_and_unknown(self):
        address = f"c{uuid4().hex[:8]}@example.com"
        good = self.account("carol", address)
        self.account("nomail")
        self.state.write_text("{}")
        self.assertNotEqual(self.manual(["nomail", "ghost", "carol"]), 0)
        self.send.assert_called_once_with(address, "carol", "carol")
        self.assertEqual(self.keys(), {good})
        self.assertIn("nomail", self.err.getvalue())
        self.assertIn("ghost", self.err.getvalue())

    def test_delivery_failure_continues_and_is_not_recorded(self):
        first = f"d{uuid4().hex[:8]}@example.com"
        second = f"e{uuid4().hex[:8]}@example.com"
        self.account("dave", first)
        ok = self.account("erin", second)
        self.state.write_text("{}")
        self.send.side_effect = [smtplib.SMTPException(), None]
        self.assertNotEqual(self.manual(["dave", "erin"]), 0)
        self.assertEqual(self.send.call_count, 2)
        self.assertEqual(self.keys(), {ok})
        self.assertIn("dave", self.err.getvalue())

    def test_dry_run_prints_without_sending_or_writing(self):
        address = f"f{uuid4().hex[:8]}@example.com"
        self.account("frank", address)
        self.account("nomail")
        self.state.write_text("{}")
        before = self.state.stat().st_ino
        self.assertNotEqual(self.manual(["frank", "nomail"], dry_run=True), 0)
        self.send.assert_not_called()
        self.assertEqual(self.state.stat().st_ino, before)
        self.assertEqual(self.state.read_text(), "{}")
        self.assertIn(f"frank {address}", self.out.getvalue())
        self.assertNotIn("nomail", self.out.getvalue())
        self.assertIn("nomail", self.err.getvalue())

    def test_missing_state_refuses_without_creating_it(self):
        self.account("gina", "g@example.com")
        self.assertNotEqual(self.manual(["gina"]), 0)
        self.send.assert_not_called()
        self.assertFalse(self.state.exists())

    def test_corrupt_state_refuses_without_sending(self):
        self.account("hank", "h@example.com")
        self.state.write_text("{")
        self.assertNotEqual(self.manual(["hank"]), 0)
        self.send.assert_not_called()
        self.assertEqual(self.state.read_text(), "{")

    def test_lookup_error_skips_account(self):
        import ldap

        address = f"i{uuid4().hex[:8]}@example.com"
        key = self.account("ivy", address)
        self.state.write_text("{}")
        real = self.lookup

        def lookup(uid):
            if uid == "broken":
                raise ldap.OPERATIONS_ERROR()
            return real(uid)

        self.lookup = lookup
        self.assertNotEqual(self.manual(["broken", "ivy"]), 0)
        self.send.assert_called_once()
        self.assertEqual(self.keys(), {key})

    def test_manual_send_waits_for_daemon_and_both_are_recorded(self):
        import threading

        address = f"j{uuid4().hex[:8]}@example.com"
        manual_key = self.account("judy", address)
        daemon_key = str(uuid4())
        self.state.write_text("{}")
        threads = []

        def daemon_send(*args):
            thread = threading.Thread(target=self.manual, args=(["judy"],))
            thread.start()
            threads.append(thread)
            thread.join(0.3)
            self.assertTrue(thread.is_alive())

        def listen(sync):
            entry(sync, daemon_key, f"k{uuid4().hex[:8]}@example.com")

        result = self.app.run(state_dir=self.directory, listen=listen, send=daemon_send,
                              report_err=Mock(), sleep=Mock(), max_attempts=3)
        threads[0].join(5)
        self.assertFalse(threads[0].is_alive())
        self.assertEqual(result, 0)
        self.send.assert_called_once_with(address, "judy", "judy")
        self.assertEqual(self.keys(), {daemon_key, manual_key})

    def test_ldap_lookup_escapes_uid_and_normalizes_entry_uuid(self):
        import ldap

        key = uuid4()
        conn = Mock()
        conn.search_s.return_value = [
            ("uid=a,ou=people", {"uid": [b"a"], "mail": [b" a@example.com "], "cn": [b"A"],
                                 "entryUUID": [str(key).upper().encode()]}),
            (None, ["ldaps://ref"]),
        ]
        found = self.app.ldap_lookup(conn, "ou=people,dc=x", "a*)(uid=b")
        self.assertEqual(found, (str(key), "a@example.com", "a", "A"))
        base, scope, flt, attrs = conn.search_s.call_args.args
        self.assertEqual((base, scope), ("ou=people,dc=x", ldap.SCOPE_SUBTREE))
        self.assertEqual(flt, r"(&(objectClass=posixAccount)(uid=a\2a\29\28uid=b))")
        self.assertIn("entryUUID", attrs)
        conn.search_s.return_value = []
        self.assertIsNone(self.app.ldap_lookup(conn, "ou=people,dc=x", "a"))
        conn.search_s.return_value = [("uid=a,o=1", {"entryUUID": [str(key).encode()]}),
                                      ("uid=a,o=2", {"entryUUID": [str(uuid4()).encode()]})]
        with self.assertRaises(ValueError):
            self.app.ldap_lookup(conn, "ou=people,dc=x", "a")

    def test_main_dispatches_send_and_defaults_to_daemon(self):
        with patch.object(self.app, "send_command", return_value=3) as command, \
                patch.object(self.app, "daemon", return_value=1) as daemon:
            self.assertEqual(self.app.main(["send", "--dry-run", "--", "a", "b"]), 3)
            command.assert_called_once_with(["a", "b"], dry_run=True)
            daemon.assert_not_called()
            self.assertEqual(self.app.main([]), 1)
            daemon.assert_called_once_with()
