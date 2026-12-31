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


def line(at, message, host="node", pid=1, app="sshd"):
    return f"<38>1 2026-12-31T{at}:10.769885+08:00 {host} {app} {pid} - - {app}[{pid}]: {message}\n"


class Watch(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.log = self.root / "messages"
        self.log.touch()
        self.enterContext(patch.multiple(watch, LOG=self.log, STATE=self.root / "state.json",
                                         CONF=self.root, LEASES=self.root, DEVICES=self.root / "devices"))
        self.enterContext(patch.dict(os.environ, SYSLOG_HOST="nas"))
        self.socket = self.enterContext(patch("socket.socket"))
        self.send = self.socket.return_value.__enter__.return_value.sendto
        watch.poll()

    def append(self, *lines):
        with self.log.open("a") as out:
            out.writelines(lines)

    def event(self, at, message, **kwargs):
        self.append(line(at, message, **kwargs))
        watch.poll()

    def messages(self):
        return [call.args[0].decode().split(" login-watch: ")[1] for call in self.send.call_args_list]

    def test_connections_and_recovery(self):
        self.event("11:00", FAIL)
        self.event("11:01", CLOSE)
        self.event("11:02", CLOSE, pid=2)
        self.event("11:03", CLOSE, host="other")
        self.event("11:04", FAIL.replace(IP, "192.0.2.2"))
        self.event("11:05", FAIL.replace("test", "another"))
        self.send.assert_not_called()
        self.event("11:10", CLOSE, pid=3)
        self.event("11:25", REPEAT)
        self.event("11:40", OK)
        self.event("11:41", OK)
        target = f"unknown device ({IP}) -> node as test (ssh)"
        self.assertEqual(self.messages(), [
            f"Login failed 3 times: {target} since 11:00.",
            f"Login recovered at 11:40: {target}, failing since 11:00."])
        self.socket.assert_called_with(watch.socket.AF_INET, watch.socket.SOCK_DGRAM)
        data, address = self.send.call_args.args
        self.assertEqual(address, ("nas", 514))
        self.assertTrue(data.startswith(b"<27>Dec 31 11:40:10 "))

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
        self.event("15:01", bad, app="sudo")
        self.event("15:02", bad, app="sudo")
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
            f"Login failed 3 times: unknown device ({IP}) -> node as test (ssh) since 12:02."])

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
            f"Login failed 3 times: a{'b' * 63} ({IP}) -> node as a{'x' * 63} (ssh) since 11:00."])
