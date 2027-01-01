import io
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import login_watch as watch


IP = "192.0.2.1"
FAIL = f"Failed password for invalid user test from {IP} port 42 ssh2"
CLOSE = f"Connection closed by authenticating user test {IP} port 42 [preauth]"
OK = f"Accepted publickey for test from {IP} port 42 ssh2"
REPEAT = f"message repeated 2 times: [ {FAIL} ]"
KEY = f"Failed publickey for test from {IP} port 42 ssh2: ED25519 SHA256:8+2OlL09sN1FpH/7N/rQuTNHNqeV1Ex6afEFoquBXEk"


def line(at, message, host="node", pid=1, app="sshd"):
    return f"<38>1 2026-12-31T{at}:10.769885+08:00 {host} {app} {pid} - - {app}[{pid}]: {message}\n"


PAM = "pam_sss(sudo:auth): authentication failure; logname=u uid=1 euid=0 tty= ruser=u rhost= user=test"
MISSING = "pam_unix(sudo:auth): auth could not identify password for [test]"
COMMAND = "test : PWD=/ ; USER=root ; COMMAND=/bin/true"


def timestamp(at):
    return watch.datetime.fromisoformat(line(at, FAIL).split()[1]).timestamp()


class Watch(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.log = self.root / "messages"
        self.log.touch()
        self.enterContext(patch.multiple(watch, LOG=self.log, STATE=self.root / "state.json",
                                         CONF=self.root, LEASES=self.root, DEVICES=self.root / "devices"))
        self.enterContext(patch.dict(os.environ, SYSLOG_HOST="nas", ALERT_MAX="3"))
        self.clock = self.enterContext(patch("time.time", return_value=timestamp("12:04")))
        self.socket = self.enterContext(patch("socket.socket"))
        self.send = self.socket.return_value.__enter__.return_value.sendto
        watch.poll()

    def append(self, *lines):
        with self.log.open("a") as out:
            out.writelines(lines)

    def event(self, at, message, now=None, **kwargs):
        self.clock.return_value = timestamp(now or at)
        record = line(at, message, **kwargs)
        if kwargs.get("app") == "sudo":
            record = record.replace("sudo 1 - - sudo[1]:", "sudo - - - sudo:")
        self.append(record)
        watch.poll()

    def messages(self):
        return [call.args[0].decode().split(" login-watch: ")[1] for call in self.send.call_args_list]

    def test_startup_without_settings(self):
        with patch.dict(os.environ, clear=True), patch.object(watch, "poll", side_effect=StopIteration):
            with self.assertRaises(StopIteration):
                watch.main()

    def test_main_retries_oserror(self):
        with patch.object(watch, "poll", side_effect=[OSError("full"), StopIteration]), \
                patch("time.sleep") as sleep, patch("sys.stderr", new_callable=io.StringIO) as stderr:
            with self.assertRaises(StopIteration):
                watch.main()
        sleep.assert_called_once_with(1)
        self.assertEqual(stderr.getvalue(), "full\n")

    def assert_retry_after_save_failure(self):
        original = watch.STATE.read_bytes()
        with patch.object(watch, "save", side_effect=OSError("full")):
            for _ in range(3):
                with self.assertRaises(OSError):
                    watch.poll()
                self.send.assert_not_called()
                self.assertEqual(watch.STATE.read_bytes(), original)
        watch.poll()
        watch.poll()
        self.send.assert_called_once()

    def test_retry_log_alert(self):
        self.append(line("12:00", REPEAT), line("12:01", FAIL))
        self.assert_retry_after_save_failure()

    def test_retry_expired_alert(self):
        self.event("12:00", REPEAT.replace("42", "43"))
        self.event("12:01", KEY)
        self.clock.return_value = timestamp("12:04")
        self.assert_retry_after_save_failure()

    def test_retry_corrupt_reset(self):
        watch.STATE.write_text("{")
        self.assert_retry_after_save_failure()
        self.assertEqual(self.messages(), ["Login watch state was corrupt and has been reset."])

    def test_expired_batch_saved_once_before_udp_failure(self):
        for host in ("first", "second"):
            self.event("12:00", REPEAT.replace("42", "43"), host=host)
            self.event("12:01", KEY, host=host)
        self.clock.return_value = timestamp("12:04")
        self.send.side_effect = [OSError("udp"), None]
        with patch.object(watch, "save", wraps=watch.save) as save:
            watch.poll()
            watch.poll()
            save.assert_called_once()
        self.assertFalse(watch.load()["pending"])
        self.assertEqual(self.send.call_count, 2)

    def test_closed_without_password(self):
        self.assertNotIn("connections", watch.load())
        for pid, message in ((1, CLOSE), (1, CLOSE), (2, CLOSE), (3, f"message repeated 3 times: [ {CLOSE} ]")):
            self.event("12:00", message, pid=pid)
            self.send.assert_not_called()
            self.assertEqual(watch.load()["groups"], {})

    def test_closed_between_failures(self):
        self.event("12:00", FAIL)
        self.event("12:01", CLOSE)
        self.event("12:02", FAIL)
        self.event("12:03", CLOSE, pid=2)
        self.send.assert_not_called()
        self.event("12:04", FAIL)
        self.send.assert_called_once()
        self.assertIn("since 12:00.", self.messages()[0])

    def test_closed_allows_cleanup(self):
        self.event("12:00", FAIL)
        self.event("12:30", CLOSE)
        self.assertEqual(watch.load()["groups"], {})
        self.send.assert_not_called()

    def test_grouping_and_recovery(self):
        self.event("11:00", FAIL)
        self.event("11:02", FAIL, pid=2)
        self.event("11:03", FAIL, host="other")
        self.event("11:04", FAIL.replace(IP, "192.0.2.2"))
        self.event("11:05", FAIL.replace("test", "another"))
        self.send.assert_not_called()
        self.event("11:10", FAIL, pid=3)
        self.event("11:25", REPEAT)
        self.event("11:40", OK)
        self.event("11:41", OK)
        target = f"unknown device ({IP}) -> node as test (ssh password)"
        self.assertEqual(self.messages(), [
            f"Login failed 3 times: {target} since 11:00.",
            f"Login recovered at 11:40: {target}, failing since 11:00."])
        self.socket.assert_called_with(watch.socket.AF_INET, watch.socket.SOCK_DGRAM)
        data, address = self.send.call_args.args
        self.assertEqual(address, ("nas", 514))
        self.assertTrue(data.startswith(b"<27>Dec 31 11:40:10 "))

    def test_publickey_fingerprint_recovery(self):
        suffix = ": ED25519 SHA256:abc"
        user = "root from 10.9.9.9 port 1 ssh2"
        for message in (REPEAT, FAIL + suffix):
            self.event("12:00", message.replace("test", user))
        self.send.assert_not_called()
        self.event("12:01", FAIL.replace("test", user))
        self.event("12:02", OK.replace("test", user) + suffix)
        self.assertEqual(watch.load()["groups"], {})
        self.assertEqual(self.messages()[-1],
                         f"Login recovered at 12:02: unknown device ({IP}) -> node as {user} (ssh password), failing since 12:00.")

    def test_accepted_fingerprint_suffix(self):
        for message in (OK + ": RSA arbitrary", OK + ": RSA SHA256:", OK + ": RSA MD5:",
                        OK.replace("test", "test ssh2: fake") + ": RSA SHA256:abc"):
            with self.subTest(message=message):
                self.assertIsNone(watch.parse(message))
        self.assertEqual(watch.parse(OK + ": RSA MD5:ab:cd"), (IP, "test", "42", "accepted", 0))

    def test_certificate_id_cannot_override_source(self):
        cert = ": ED25519-CERT SHA256:abc ID "
        tail = " (serial 42) CA RSA SHA256:def"
        for identity in ("test key", "test from 10.9.9.9 port 1 ssh2" + cert + "fake"):
            with self.subTest(identity=identity):
                message = OK + cert + identity + tail
                self.assertEqual(watch.parse(message), (IP, "test", "42", "accepted", 0))

    def test_window_success_and_timeout(self):
        self.event("12:00", REPEAT)
        self.event("12:01", OK)
        self.event("12:02", FAIL)
        self.event("12:09", FAIL)
        self.event("12:13", FAIL)
        self.send.assert_not_called()
        self.event("12:14", FAIL)
        self.assertIn("since 12:09.", self.messages()[0])
        self.event("12:44", OK)
        self.event("12:45", REPEAT)
        self.assertEqual(self.send.call_count, 1)
        self.event("12:46", FAIL.replace("invalid user ", ""))
        self.event("13:16", REPEAT)
        self.event("13:17", FAIL)
        self.assertEqual(self.send.call_count, 3)

    def test_sudo(self):
        bad = "test : 3 incorrect password attempts ; TTY=pts/1 ; COMMAND=/bin/true"
        good = "test : TTY=pts/1 ; PWD=/ ; USER=root ; COMMAND=/bin/true"
        for _ in range(3):
            self.event("15:00", "pam_unix(sudo:auth): authentication failure", app="sudo")
        self.send.assert_not_called()
        self.event("15:00", bad, app="sudo")
        self.send.assert_not_called()
        for _ in range(2):
            self.event("15:01", PAM, app="sudo")
            self.event("15:01", "pam_sss(sudo:auth): received for user test: 10 (User not known)", app="sudo")
        self.send.assert_not_called()
        self.event("15:02", PAM, app="sudo")
        self.event("15:02", "test : (command continued) ; COMMAND=/bin/true", app="sudo")
        self.event("15:02", COMMAND + " (command continued)", app="sudo")
        self.event("15:02", COMMAND + " incorrect password", app="sudo")
        self.event("15:03", good, app="sudo")
        self.assertEqual(self.messages(), [
            "Login failed 3 times: local -> node as test (sudo) since 15:01.",
            "Login recovered at 15:03: local -> node as test (sudo), failing since 15:01."])

    def test_tail_restart_and_rotation(self):
        watch.STATE.unlink()
        self.append(line("12:00", REPEAT), line("12:01", FAIL))
        watch.poll()
        self.append(line("12:02", FAIL))
        watch.poll()
        self.append(line("12:03", FAIL))
        self.log.rename(self.root / "messages_20261231")
        watch.poll()
        self.append(line("12:04", FAIL)[:-1])
        watch.poll()
        self.send.assert_not_called()
        self.append("\n")
        watch.poll()
        watch.poll()
        self.assertEqual(self.messages(), [
            f"Login failed 3 times: unknown device ({IP}) -> node as test (ssh password) since 12:02."])

    def test_in_place_truncation(self):
        self.event("12:00", REPEAT)
        self.log.write_text(line("12:01", FAIL))
        watch.poll()
        watch.poll()
        self.assertEqual(self.messages(), [
            f"Login failed 3 times: unknown device ({IP}) -> node as test (ssh password) since 12:00."])

    def test_device(self):
        when = watch.datetime.fromisoformat("2026-12-31T11:00:00+08:00")
        (self.root / "dhcpd.leases").write_text(f"""
lease {IP} {{
 starts 4 2026/12/31 02:00:00;
 ends 4 2026/12/31 04:00:00;
 hardware ethernet ab:cd:ef:12:34:56;
 client-hostname "mobile";
}}
lease {IP} {{
 starts 4 2026/12/31 04:00:00;
 ends 4 2026/12/31 12:00:00;
 client-hostname "wrong";
}}
""")
        self.assertEqual(watch.device(IP, when), "mobile (self-reported)")
        watch.DEVICES.write_text("AB-CD-EF-12-34-56, Office Laptop\n")
        self.assertEqual(watch.device(IP, when), "Office Laptop")
        (self.root / "dhcpd_lan.conf").write_text(f"""
host reserved {{
 #dev_name "a\x1b{'b' * 80}";
 hardware ethernet ab:cd:ef:12:34:56;
 fixed-address {IP};
}}
""")
        user = "a\x1b" + "x" * 80
        self.event("11:00", REPEAT.replace("test", user))
        self.event("11:01", FAIL.replace("test", user))
        self.assertEqual(self.messages(), [
            f"Login failed 3 times: a{'b' * 63} ({IP}) -> node as a{'x' * 63} (ssh password) since 11:00."])

    def test_session_and_forged_source(self):
        user = "root from 10.9.9.9 port 1 ssh2"
        for message in (FAIL, FAIL, FAIL, OK):
            self.event("12:00", message.replace("test", user), app="sshd-session")
        self.assertEqual(len(self.messages()), 2)
        for message in self.messages():
            self.assertIn(f"({IP}) -> node as {user} (ssh password)", message)

    def test_last_ssh_endpoint(self):
        user = "root from 10.9.9.9 port 1 ssh2"
        for message, count in ((FAIL, 1), (OK, 0)):
            forged = message.replace("test", user).replace(IP, "2001:db8::1")
            with self.subTest(message=forged):
                self.assertEqual(watch.parse(forged), ("2001:db8::1", user, "42", "password" if count else "accepted", count))

    def test_invalid_sources_and_trailing_data(self):
        for message in (FAIL, OK):
            for bad in (message.replace(IP, "999.0.0.1"), message + " garbage"):
                with self.subTest(message=bad):
                    self.assertIsNone(watch.parse(bad))

    def test_sudo_missing_password_and_ldap(self):
        for _ in range(3):
            for message in ("pam_unix(sudo:auth): authentication failure", PAM.replace("failure", "success"),
                            "pam_unix(sudo:auth): conversation failed", MISSING, PAM):
                self.event("12:00", message, app="sudo")
        self.send.assert_not_called()
        self.event("12:00", MISSING, app="sudo")
        for _ in range(3):
            self.event("12:00", PAM, host="other", app="sudo")
            self.event("12:00", PAM, app="sudo")
        self.assertEqual(self.send.call_count, 1)
        self.assertIn("other as test", self.messages()[0])
        self.event("12:01", PAM, app="sudo")
        self.event("12:02", COMMAND, app="sudo")
        self.assertEqual(self.send.call_count, 3)
        self.assertIn("Login recovered", self.messages()[-1])

    def test_quoted_dhcp_fields(self):
        when = watch.datetime.fromtimestamp(timestamp("12:00"), watch.timezone.utc)
        (self.root / "dhcpd.conf").write_text(fr'host a {{ #dev_name "x \" }} host fake {{ fixed-address {IP}; }}"; }}')
        (self.root / "a.leases").write_text(fr'''
lease 192.0.2.2 {{
 client-hostname "x \" }} lease {IP} {{ starts 4 2026/12/31 03:59:00; ends never; }}";
}}
lease {IP} {{
 client-hostname "phone \" }} lease";
 starts 4 2026/12/31 03:00:00;
 ends never;
}}
''')
        self.assertEqual(watch.device(IP, when), 'phone " } lease (self-reported)')

    def test_alert_limit(self):
        for i in range(5):
            self.event("12:00" if i < 3 else "12:09", REPEAT.replace("2 times", "3 times"),
                       host=str(i))
        self.assertEqual(self.send.call_count, 4)
        self.assertEqual(self.messages()[-1],
                         f"Login failures from {IP} exceeded 3 alerts, further alerts suppressed for 10 minutes.")
        self.event("12:10", OK, host="0")
        self.event("12:10", OK, host="3")
        self.event("12:18", REPEAT.replace("2 times", "3 times"), host="5")
        self.assertEqual(self.send.call_count, 4)
        self.event("12:19", REPEAT.replace("2 times", "3 times"), host="6")
        self.event("12:20", OK, host="4")
        self.assertEqual(self.send.call_count, 5)

    def test_sudo_limit_by_host(self):
        with patch.dict(os.environ, ALERT_MAX="1"):
            for host in ("node", "other"):
                for user in ("a", "b", "c"):
                    for _ in range(3):
                        self.event("12:00", PAM.replace("test", user), host=host, app="sudo")
                self.assertIn(f"from {host} exceeded 1 alerts", self.messages()[-1])
        self.assertEqual(self.send.call_count, 4)

    def test_corrupt_state(self):
        initial = watch.load()
        for bad in ("", "{", "{}", json.dumps(dict(initial, offset="1")),
                    json.dumps(dict(initial, groups={"x": {"last": 1, "times": [4]}}))):
            with self.subTest(bad=bad):
                self.send.reset_mock()
                self.append(line("12:00", REPEAT), line("12:01", FAIL))
                watch.STATE.write_text(bad)
                watch.poll()
                watch.poll()
                self.assertEqual(watch.STATE.with_suffix(".json.bad").read_text(), bad)
                self.assertEqual(watch.load()["offset"], self.log.stat().st_size)
                self.assertEqual(self.messages(), ["Login watch state was corrupt and has been reset."])

    def test_sync_before_replace(self):
        seen = []
        with patch("os.fsync", side_effect=lambda fd: seen.append(os.fstat(fd).st_size)):
            watch.save(watch.load())
        self.assertEqual(seen, [watch.STATE.stat().st_size])

    def test_fast_host(self):
        self.event("12:00", REPEAT)
        self.event("18:00", REPEAT, host="fast", now="12:01")
        self.event("12:02", FAIL)
        self.event("18:01", FAIL, host="fast", now="12:02")
        self.assertEqual(self.send.call_count, 2)
        self.assertIn("since 12:01.", self.messages()[1])

    def test_backlog(self):
        self.event("11:00", REPEAT, now="12:00")
        self.event("11:01", FAIL, now="12:00")
        self.assertTrue(watch.load()["groups"])
        self.send.assert_not_called()
        self.event("12:00", REPEAT)
        self.event("12:01", FAIL)
        self.event("12:02", OK, now="12:33")
        self.assertFalse(watch.load()["groups"])
        self.assertEqual(self.send.call_count, 1)

    def test_pending_connection_and_repeated_keys(self):
        self.event("12:00", f"message repeated 5 times: [ {KEY} ]")
        self.event("12:01", KEY.replace("ED25519", "RSA"), pid=2)
        self.event("12:01", CLOSE, host="other")
        self.event("12:01", CLOSE.replace(IP, "192.0.2.2"))
        self.event("12:01", CLOSE.replace("42", "1"))
        state = watch.load()
        self.assertEqual(len(state["pending"]), 1)
        self.assertEqual(state["groups"], {})
        self.event("12:02", CLOSE, pid=3, app="sshd-session")
        self.event("12:02", CLOSE)
        state = watch.load()
        self.assertFalse(state["pending"])
        group = state["groups"][json.dumps([IP, "node", "test", "ssh"])]
        self.assertEqual(group["times"], [line("12:02", CLOSE).split()[1]])
        self.assertEqual(group["methods"], ["key"])

    def test_key_endings(self):
        for user in ("authenticating user", "invalid user"):
            for prefix in ("Connection closed by", "Connection reset by", "Disconnected from", "Disconnecting"):
                with self.subTest(user=user, prefix=prefix):
                    key = KEY.replace("for test", "for invalid user test") if user == "invalid user" else KEY
                    reason = ": Too many authentication failures" if prefix == "Disconnecting" else ""
                    self.event("12:00", key)
                    self.event("12:01", f"{prefix} {user} test {IP} port 42{reason} [preauth]")
                    self.assertEqual(len(watch.load()["groups"]), 1)
                    self.event("12:01", OK)
        self.send.assert_not_called()

    def test_cancel_and_accepted(self):
        for message in (FAIL.replace("password", "none"), f"Invalid user test from {IP} port 42", CLOSE):
            self.event("12:00", message)
        self.assertFalse(watch.load()["pending"])
        self.assertFalse(watch.load()["groups"])
        for accepted in (OK.replace("publickey", "password"), OK + ": RSA SHA256:xxx"):
            self.event("12:01", KEY)
            self.event("12:02", accepted, pid=2)
            self.assertFalse(watch.load()["pending"])
            self.event("12:02", CLOSE)
            self.assertFalse(watch.load()["groups"])
        self.send.assert_not_called()

    def test_password_cancels_and_blocks_keys_until_close(self):
        for message in (KEY, REPEAT, KEY, CLOSE):
            self.event("12:00", message)
        self.send.assert_not_called()
        self.event("12:01", KEY)
        self.event("12:02", CLOSE)
        self.event("12:03", FAIL)
        self.event("12:04", OK)
        self.assertEqual(len(self.messages()), 2)
        for message in self.messages():
            self.assertIn("(ssh key and password)", message)

    def test_accepted_clears_earlier_key_on_another_connection(self):
        self.event("12:00", KEY)
        self.event("12:01", OK.replace("42", "43"))
        self.event("12:02", REPEAT.replace("42", "44"))
        self.clock.return_value = timestamp("12:03")
        watch.poll()
        self.send.assert_not_called()

    def test_expire_key_before_backlogged_passwords(self):
        self.append(line("12:00", KEY), line("12:15", REPEAT.replace("42", "43")))
        self.clock.return_value = timestamp("12:15")
        watch.poll()
        self.send.assert_not_called()
        self.event("12:16", FAIL)
        self.send.assert_called_once()
        self.assertIn("(ssh password) since 12:15.", self.messages()[0])

    def test_key_timeout_at_password_window_boundary(self):
        self.event("12:00", REPEAT.replace("42", "43"))
        self.event("12:07", KEY)
        self.clock.return_value = timestamp("12:10")
        watch.poll()
        self.send.assert_called_once()
        self.assertIn("(ssh key and password) since 12:00.", self.messages()[0])
        self.assertTrue(self.send.call_args.args[0].startswith(b"<27>Dec 31 12:10:10 "))

    def test_ssh_line_confirms_keys_in_order_before_its_own_alert(self):
        self.append(line("12:00", REPEAT.replace("42", "43"), host="first"),
                    line("12:00", REPEAT.replace("42", "43"), host="second"),
                    line("12:01", KEY, host="second"), line("12:00", KEY, host="first"),
                    line("12:04", f"message repeated 3 times: [ {FAIL} ]", host="third"))

        def check_saved(*args):
            state = watch.load()
            self.assertEqual(state["offset"], self.log.stat().st_size)
            self.assertFalse(state["pending"])
            self.assertEqual(len(state["alerts"][IP]), 3)

        self.send.side_effect = check_saved
        with patch.object(watch, "save", wraps=watch.save) as save:
            watch.poll()
            save.assert_called_once()
        self.assertEqual(len(self.messages()), 3)
        for message, host in zip(self.messages(), ("first", "second", "third")):
            self.assertIn(f"-> {host} as test", message)

    def test_key_timeout_without_input(self):
        self.event("18:00", KEY, now="12:00")
        self.event("12:01", REPEAT.replace("42", "43"))
        self.clock.return_value = timestamp("12:00") + 179
        watch.poll()
        self.send.assert_not_called()
        self.clock.return_value += 1
        watch.poll()
        self.assertFalse(watch.load()["pending"])
        self.assertIn("(ssh key and password) since 12:01.", self.messages()[0])
        self.assertTrue(self.send.call_args.args[0].startswith(b"<27>Dec 31 12:03:10 "))

    def test_key_window_limit_and_reset(self):
        with patch.dict(os.environ, ALERT_MAX="1"):
            self.event("12:00", FAIL.replace("42", "1"))
            for at in ("12:11", "12:12", "12:13"):
                self.event(at, KEY)
                self.event(at, CLOSE)
            self.event("12:43", OK)
            self.assertEqual(len(self.messages()), 1)
            self.assertIn("(ssh key) since 12:11.", self.messages()[0])
            self.event("12:44", REPEAT.replace("2 times", "3 times"))
            for _ in range(3):
                self.event("12:45", KEY, host="other")
                self.event("12:45", CLOSE, host="other")
            self.event("12:46", OK, host="other")
            self.assertIn("exceeded 1 alerts", self.messages()[-1])
            self.assertEqual(len(self.messages()), 3)

    def test_pending_limit_and_validation(self):
        self.append(line("12:03", KEY), line("12:02", KEY.replace("42", "1")))
        self.append(*(line("12:04", KEY.replace("42", str(port))) for port in range(1000, 1999)))
        watch.poll()
        state = watch.load()
        self.assertEqual(len(state["pending"]), 1000)
        self.event("12:04", CLOSE.replace("42", "1"))
        self.assertFalse(watch.load()["groups"])
        conn, entry = next(iter(state["pending"].items()))
        for bad in ([], {"bad": entry}, {conn: {}}, {conn: dict(entry, user=1)}, {conn: dict(entry, stamp="bad")}):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                watch.save(dict(state, pending=bad))
                watch.load()

    def test_pending_backlog(self):
        self.append(*(line("11:00", KEY.replace("42", str(port))) for port in range(1, 4)))
        watch.poll()
        self.assertFalse(watch.load()["pending"])
        self.assertTrue(watch.load()["groups"])
        self.send.assert_not_called()

    def test_timeout_during_rotation_counts_connection_once(self):
        self.event("12:00", KEY)
        self.log.rename(self.root / "messages_old")
        self.clock.return_value = timestamp("12:03")
        watch.poll()
        self.assertFalse(watch.load()["pending"])
        self.event("12:04", KEY)
        self.event("12:04", CLOSE)
        self.event("12:05", FAIL)
        self.send.assert_not_called()
        self.event("12:06", FAIL)
        self.assertIn("(ssh key and password) since 12:03.", self.messages()[0])

    def test_accepted_after_key_recovers_password_alert(self):
        self.event("12:00", REPEAT.replace("2 times", "3 times"))
        self.append(line("12:01", KEY.replace("42", "43")),
                    line("12:02", OK.replace("42", "43"), pid=2))
        self.clock.return_value = timestamp("12:05")
        watch.poll()
        self.assertFalse(watch.load()["pending"])
        self.assertFalse(watch.load()["groups"])
        self.assertIn("(ssh password), failing since 12:00.", self.messages()[-1])
