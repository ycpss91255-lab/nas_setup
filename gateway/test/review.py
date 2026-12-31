import unittest
from unittest.mock import patch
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
