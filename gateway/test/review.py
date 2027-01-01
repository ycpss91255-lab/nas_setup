from tempfile import TemporaryDirectory
import unittest
from unittest.mock import call, patch
from urllib.parse import urlsplit
import cutover as c


class Review(unittest.TestCase):
    def test_pid(self):
        with patch.object(c, "remote", side_effect=[b"123", b"dhcpd\0/etc/dhcp/dhcpd_docker0.conf\0"]):
            with self.assertRaises(c.Failure):
                c.pid({"DHCP_IF": "eth0"})

    def test_tls(self):
        with self.assertRaises(c.Failure):
            c.NAS(dict(NAS_WEB=urlsplit("https://nas.example.net"), NAS_CACERT=""))

    def test_restore(self):
        with patch("sys.argv", ["tool", "restore-lease", "--seconds", "7200"]):
            self.assertEqual(c.arguments(c.Path.cwd())[1], "restore-lease")

    @patch("sys.argv", ["tool", "--config", "conf", "restore-lease", "--seconds", "7200"])
    @patch.object(c, "read_kv")
    @patch.object(c, "pid", return_value="123")
    @patch.object(c, "remote")
    @patch.object(c, "snapshot")
    @patch("subprocess.Popen")
    def test_restore_cleanup(self, popen, snapshot, remote, pid, read_kv):
        backup = TemporaryDirectory()
        self.addCleanup(backup.cleanup)
        read_kv.return_value = dict(BACKUP_DIR=backup.name, DHCP_IF="eth0", NAS_SSH="nas", HELPER_DIR="/helper")
        nm = "[interface0]\nifname=eth0\noption_routers=192.0.2.1\nmax_lease_time=3600"
        dh = "option routers 192.0.2.1;\ndefault-lease-time 3600;\nmax-lease-time 3600;"
        snapshot.return_value = {"nm_dhcpd.conf": nm, "dhcpd_eth0.conf": dh}
        remote.return_value = nm.encode()
        child = popen.return_value
        for error in (KeyboardInterrupt(), c.subprocess.TimeoutExpired("bash", 200)):
            child.reset_mock()
            child.wait.side_effect = [error, c.subprocess.TimeoutExpired("bash", 30), 0]
            with self.assertRaises(type(error)) as caught:
                c.main()
            self.assertIs(caught.exception, error)
            self.assertEqual(child.method_calls, [call.wait(timeout=200), call.terminate(),
                                                  call.wait(timeout=30), call.kill(), call.wait()])

    def test_timeout(self):
        for reply in ("timeout", '"timeout"'):
            nas = c.NAS(dict(NAS_WEB=urlsplit("http://127.0.0.1")))
            with patch.object(nas, "request", side_effect=["17", reply]):
                nas.apply({})

    @patch("time.sleep")
    def test_retry(self, sleep):
        with patch.object(c, "verify", side_effect=[c.Failure("等待"), None]) as verify:
            c.wait_verify({"WAIT_SECONDS": "1"}, None, 1)
            self.assertEqual(verify.call_count, 2)
            sleep.assert_called_once_with(1)

    def test_logout(self):
        nas = c.NAS(dict(NAS_WEB=urlsplit("http://127.0.0.1")))
        nas.sid = nas.user = "test"
        with patch.object(nas, "request", side_effect=OSError):
            nas.logout()


if __name__ == "__main__":
    unittest.main()
