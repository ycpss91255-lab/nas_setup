import io
import runpy
import unittest
from contextlib import redirect_stderr
from pathlib import Path

alert = runpy.run_path(str(Path(__file__).resolve().parents[1] / "zabbix/zabbix-alert.py"))


class CertificateConfig(unittest.TestCase):
    def test_defaults(self):
        self.assertEqual(alert["cert_config"]({"CERT_HOST": "nas.example.test"}),
                         ("nas.example.test", "", [636], 60, "1h"))

    def test_invalid(self):
        for key, values in {
            "CERT_HOST": ["bad,name"],
            "CERT_ADDRESS": ["bad]"],
            "CERT_PORTS": ["", "0", "65536", "636,", "636,636", "ldap"],
            "CERT_WARN_DAYS": ["0", "-1", "1.5"],
            "CERT_INTERVAL": ["0", "9s", "hour"],
        }.items():
            for value in values:
                with self.subTest(key=key, value=value), redirect_stderr(io.StringIO()) as errors:
                    with self.assertRaises(SystemExit):
                        alert["cert_config"]({"CERT_HOST": "nas.example.test", key: value})
                    self.assertIn(key, errors.getvalue())


if __name__ == "__main__":
    unittest.main()
