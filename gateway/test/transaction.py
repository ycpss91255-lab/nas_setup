import os
import runpy
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
import cutover as c

HERE = Path(__file__).resolve().parent
request = runpy.run_path(str(HERE/"fake-nas.py"))["request"]


class Transaction(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(temp.name)
        env = patch.dict(os.environ, T=temp.name, PATH=str(HERE)+":"+os.environ["PATH"])
        env.start()
        self.addCleanup(env.stop)
        raw = (HERE/"cutover.bats").read_text()
        c.subprocess.run(["bash", "-c", raw[raw.index("fixture()"):raw.index("teardown()")]+"fixture"], check=True)
        Path("mode").touch()
        Path("pw").write_text("pw+xyz")
        Path("pw").chmod(0o600)
        Path("list").write_text("node node.example.net")
        Path("hosts").write_text("192.0.2.1 jump gw\n192.0.2.4 sim\n")
        Path("conf").write_text((HERE.parent/"cutover.conf.example").read_text() + f"""
NAS_WEB=http://127.0.0.1
NAS_USER=owner
NAS_PW_FILE={temp.name}/pw
SUDO_PW_FILE={temp.name}/pw
HOSTS_LIST={temp.name}/list
BACKUP_DIR={temp.name}/backups
WAIT_SECONDS=0
NAS_DNS=
""")
        self.cfg = c.read_kv(Path("conf"))
        for mock in (patch("time.sleep"), patch.object(c.NAS, "request", lambda _, path, body=None, *a:
                     request("POST" if body else "GET", path, body))):
            mock.start()
            self.addCleanup(mock.stop)

    def operate(self, action="cutover"):
        c.operate(self.cfg, "conf", action, False, True)

    def test_restore(self):
        self.operate()
        card = c.interface(Path("nm.conf").read_text(), "eth0")[0]
        self.assertEqual(card["domain_name_server4_1"], self.cfg["DNS_SERVER"])
        self.assertEqual(card["domain_name_server4_2"], "203.0.113.53")
        self.assertEqual(card["speed"], "0")
        self.assertEqual(c.card_payload(self.cfg, card)["speed"], "auto")
        self.assertEqual(c.card_payload(self.cfg, dict(card, speed="1000"))["speed"], "1000")
        self.assertEqual(Path("backups/current.json").stat().st_mode & 0o777, 0o600)
        Path("dhcpd_eth0.conf").write_text("broken")
        self.operate("rollback")
        self.assertIn("domain_name_server4_type = 0", Path("nm.conf").read_text())
        self.assertIn("192.0.2.3", Path("nm.conf").read_text())
        self.assertIn("jump gw", Path("hosts").read_text())

    def test_mail(self):
        self.cfg["MAIL_TEST_CMD"] = "mail-test"
        self.operate()
        log = Path("ssh.log").read_text()
        for command in ("getent hosts intranet.example.net", "getent hosts example.net", "mail-test"):
            self.assertEqual(log.count("nas.example.net " + command), 1)

    def test_resolver_failure(self):
        self.cfg["PROBE_NAME"] = "missing.example.net"
        self.cfg["MAIL_TEST_CMD"] = "mail-test"
        with self.assertRaises(c.Failure):
            self.operate()
        log = Path("ssh.log").read_text()
        self.assertNotIn("mail-test", log)
        self.assertNotIn("jump-gateway.sh strict", log)

    def test_mail_failure(self):
        self.cfg["MAIL_TEST_CMD"] = "mail-error"
        with self.assertRaises(c.Failure):
            self.operate()
        self.assertNotIn("jump-gateway.sh strict", Path("ssh.log").read_text())

    def test_fallback(self):
        Path("dhcpd_eth0.conf").write_text(Path("dhcpd_eth0.conf").read_text().replace("86400", "42"))
        self.cfg.update(NAS_DNS2="", PROBE_NAME="")
        self.operate("rollback")
        self.assertIn("test.example.net", Path("ssh.log").read_text())
        self.assertIn("86400", Path("dhcpd_eth0.conf").read_text())

    def test_drift(self):
        Path("mode").write_text("drift")
        with self.assertRaises(c.Failure):
            self.operate()
        self.assertNotIn("jump-gateway.sh strict", Path("ssh.log").read_text())

    def test_guard(self):
        def jump(cfg, action):
            if action == "apply":
                self.assertIn("authLogin", Path("calls").read_text())
            if action == "applied":
                raise RuntimeError
        with patch.object(c, "jump", jump), self.assertRaisesRegex(c.Failure, "rollback"):
            self.operate()
        self.assertFalse(Path("put").exists())

    def test_status(self):
        self.operate()
        with patch("sys.argv", ["cutover", "--config", "conf", "status"]):
            c.main()
            with patch.object(c.leases, "batch", return_value={"node.example.net":"失敗"}):
                with self.assertRaises(c.Failure):
                    c.main()

    def test_hosts_failure(self):
        old = Path("hosts").read_bytes()
        with patch.object(c, "resolve_alias", side_effect=c.Failure("DNS")):
            with self.assertRaises(c.Failure):
                self.operate()
        self.assertEqual(Path("hosts").read_bytes(), old)
        self.assertEqual(next(Path().glob("hosts.bak-*-gateway")).read_bytes(), old)

    def test_unrecognized(self):
        raw = Path("nm.conf").read_text()
        for old, new in (("STATIC", "DHCP"), ("type=0", "type=3"), ("192.0.2.2", "192.0.2.7"),
                         ("192.0.2.1", "192.0.2.7"), ("speed=0", "speed=99999")):
            Path("nm.conf").write_text(raw.replace(old, new))
            with self.assertRaises(c.Failure):
                self.operate()
            self.assertFalse(Path("put").exists())

    def test_lost(self):
        with patch.object(c.leases, "batch", return_value={"node.example.net": "成功"}):
            with self.assertRaises(c.Failure):
                self.operate()
        self.assertNotIn("jump-gateway.sh strict", Path("ssh.log").read_text())


if __name__ == "__main__":
    unittest.main()
