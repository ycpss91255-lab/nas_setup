import contextlib
import io
import json
import re
import secrets
import socket
import smtplib
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch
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
        self.address = f"student@{uuid4().hex}"
        self.send = Mock()
        self.error = Mock()

    def keys(self):
        data = json.loads(self.state.read_text())
        self.assertIsInstance(data, dict)
        return set(data)

    def consume(self, listen):
        return self.app.run(state_dir=self.directory, listen=listen, send=self.send,
                           report_err=self.error, sleep=Mock(), max_attempts=3)

    def test_baseline_saved_only_at_refresh_done(self):
        other = str(uuid4())

        def initial(sync):
            entry(sync, self.key, self.address)
            entry(sync, other, uid="other")
            self.assertFalse(self.state.exists())
            sync.syncrepl_refreshdone()
            self.assertEqual(self.keys(), {self.key, other})

        self.assertEqual(self.consume(initial), 0)
        self.send.assert_not_called()
        self.error.assert_not_called()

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
        self.assertRegex(self.error.call_args.args[0], r"[一-鿿]")
        self.assertEqual(self.state.read_text(), "{")

    def test_fatal_exception(self):
        self.assertNotEqual(self.consume(Mock(side_effect=RuntimeError())), 0)
        self.error.assert_called_once()

    def test_outage_survives_restart_until_recovery(self):
        from ldap import SERVER_DOWN

        down = Mock(side_effect=SERVER_DOWN())
        sleep = Mock()
        self.assertNotEqual(self.app.run(state_dir=self.directory, listen=down,
                                        send=self.send, report_err=self.error,
                                        sleep=sleep, max_attempts=3), 0)
        self.assertEqual(down.call_count, 3)
        first, second = sleep.call_args_list
        self.assertGreater(first.args[0], 0)
        self.assertGreater(second.args[0], first.args[0])
        self.error.assert_called_once()
        self.assertNotEqual(self.consume(down), 0)
        self.error.assert_called_once()
        self.assertEqual(self.consume(lambda sync: sync.syncrepl_refreshdone()), 0)
        self.assertNotEqual(self.consume(down), 0)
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
        sender = f"sender@{uuid4().hex}"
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
                              sender=sender, password_file=path, template=template)
        self.assertNotIn(secret, output.getvalue())
        smtp.assert_called_once()
        self.assertEqual(smtp.call_args.args[1], 465)
        client.login.assert_called_once_with(sender, secret)
        client.send_message.assert_called_once()
        message = client.send_message.call_args.args[0]
        self.assertEqual(message["From"], sender)
        self.assertEqual(message["To"], self.address)
        self.assertEqual(message["Subject"], subject)
        self.assertEqual(message.get_content().splitlines(), [
            "小明 你好：",
            "你的實驗室帳號已經建立好了。",
            "帳號：student",
            f"請先登入 NAS 改密碼：{url}",
            "這封信由系統自動寄出，請不要直接回覆。",
        ])

    def test_syslog_err_datagram(self):
        host = uuid4().hex
        message = "帳號通知服務連線失敗。"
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
