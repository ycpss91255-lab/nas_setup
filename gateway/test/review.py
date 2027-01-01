import unittest
from unittest.mock import patch
import cutover as c


class Review(unittest.TestCase):
    def test_pid(self):
        with patch.object(c, "remote", side_effect=[b"123", b"dhcpd\0/etc/dhcp/dhcpd_docker0.conf\0"]):
            with self.assertRaises(c.Failure):
                c.pid({"DHCP_IF": "eth0"})

    def test_api(self):
        nas = c.NAS(dict(NAS_SSH="nas", _deadline=12))
        with patch("time.monotonic", return_value=10), patch("subprocess.run") as run:
            run.return_value.returncode = 0
            run.return_value.stdout = b"ok200"
            self.assertEqual(nas.request("/test?sid=private", '{"name":"test"}'), "ok")
            args, kwargs = run.call_args
            self.assertNotIn("private", str(args))
            self.assertNotIn("name", str(args))
            self.assertIn(b"https://127.0.0.1:443/test?sid=private", kwargs["input"])
            self.assertEqual(kwargs["timeout"], 2)

    def test_restore(self):
        with patch("sys.argv", ["tool", "restore-lease", "--seconds", "7200"]):
            self.assertEqual(c.arguments(c.Path.cwd())[1], "restore-lease")

    def test_timeout(self):
        for reply in ("timeout", '"timeout"'):
            nas = c.NAS({})
            with patch.object(nas, "request", side_effect=["17", reply]):
                nas.apply({})

    @patch("time.sleep")
    def test_retry(self, sleep):
        with patch.object(c, "verify", side_effect=[c.Failure("等待"), None]) as verify:
            c.wait_verify({"WAIT_SECONDS": "1"}, None, 1)
            self.assertEqual(verify.call_count, 2)
            sleep.assert_called_once_with(1)

    def test_http_error(self):
        with patch.object(c, "remote", return_value=b"private403"), self.assertRaises(c.Failure) as error:
            c.NAS({}).request("/test")
        self.assertNotIn("private", str(error.exception))


if __name__ == "__main__":
    unittest.main()
