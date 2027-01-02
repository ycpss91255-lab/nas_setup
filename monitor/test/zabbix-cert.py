import io
import runpy
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import Mock, patch

alert = runpy.run_path(str(Path(__file__).resolve().parents[1] / "zabbix/zabbix-alert.py"))


class CertificateConfig(unittest.TestCase):
    def test_defaults(self):
        self.assertEqual(alert["cert_config"]({"CERT_HOST": "nas.example.test"}),
                         ("nas.example.test", "", [636], [], 60, 14, 180, "1h"))

    def test_ipv4(self):
        self.assertEqual(alert["cert_config"]({"CERT_HOST": "192.0.2.2", "CERT_ADDRESS": "192.0.2.3"})[:2],
                         ("192.0.2.2", "192.0.2.3"))

    def test_bad_ca(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "ca.pem"
            for content, message in (("invalid", "notAfter"), ("-----BEGIN RSA PRIVATE KEY-----", "private key")):
                path.write_text(content)
                with redirect_stderr(io.StringIO()) as errors, self.assertRaises(SystemExit):
                    alert["ca_expiry"](str(path))
                self.assertIn(message, errors.getvalue())

    def test_certificate_plan(self):
        section = alert["section_cert"]
        mocks = {name: Mock() for name in ("ca_expiry", "ensure_host", "ensure_agent_interface",
                                           "sync_checks", "set_dependencies", "log")}
        mocks["ca_expiry"].return_value = 1900000000
        with patch.dict(section.__globals__, mocks):
            section(None, {"CERT_HOST": "nas.example.test", "CERT_PORTS": "443,636",
                           "CERT_CA_FILE": "/test/ca.pem", "CA_WARN_DAYS": "90"})
        mocks["ca_expiry"].assert_called_once_with("/test/ca.pem")
        macros = mocks["ensure_host"].call_args.args[2]
        self.assertEqual(macros, {"{$CA_NOT_AFTER}": "1900000000", "{$CA_WARN_DAYS}": "90",
                                  "{$CERT_WARN_DAYS}": "60", "{$CERT_CRIT_DAYS}": "14"})
        triggers = mocks["sync_checks"].call_args.args[3]
        expr = {t["description"]: t["expression"] for t in triggers}
        self.assertEqual(len(expr), 9)
        self.assertEqual(expr["Lab certificates: CA expires in less than {$CA_WARN_DAYS} days"],
                         "{$CA_NOT_AFTER}-now()<{$CA_WARN_DAYS}*86400 and last(/Lab certificates/cert.not_after[443])>0")
        deps = mocks["set_dependencies"].call_args.args[2]
        for port in (443, 636):
            prefix = f"Lab certificates: nas.example.test:{port}"
            self.assertEqual(expr[prefix + " has no data"],
                             f"nodata(/Lab certificates/cert.not_after[{port}],10800s)=1")
            self.assertEqual(deps[prefix + " expires in less than {$CERT_WARN_DAYS} days"],
                             prefix + " expires in less than {$CERT_CRIT_DAYS} days")

    def test_sites(self):
        section = alert["section_cert"]
        mocks = {name: Mock() for name in ("ca_expiry", "ensure_host", "ensure_agent_interface",
                                           "sync_items", "sync_triggers", "set_dependencies", "log")}
        mocks["ca_expiry"].return_value = 1900000000
        with patch.dict(section.__globals__, mocks):
            section(None, {"CERT_HOST": "nas.example.test", "CERT_ADDRESS": "192.0.2.2",
                           "CERT_SITES": "web.example.test"})
        items = {i["key_"]: i for i in mocks["sync_items"].call_args.args[2]}
        self.assertEqual(set(items), {
            "web.certificate.get[nas.example.test,636,192.0.2.2]", "cert.not_after[636]", "cert.result[636]",
            "web.certificate.get[web.example.test,443]", "cert.not_after[web.example.test,443]",
            "cert.result[web.example.test,443]"})
        self.assertEqual(items["cert.result[web.example.test,443]"]["master_key"],
                         "web.certificate.get[web.example.test,443]")
        self.assertEqual(len({i["name"] for i in items.values()}), 6)
        expr = {t["description"]: t["expression"] for t in mocks["sync_triggers"].call_args.args[2]}
        self.assertEqual(expr["Lab certificates: web.example.test:443 has no data"],
                         "nodata(/Lab certificates/cert.not_after[web.example.test,443],10800s)=1")

    def test_invalid(self):
        for key, values in {
            "CERT_HOST": ["bad,name", "::1", "bad..name", "-bad", "bad-", "a"*64, "192.0.2.999"],
            "CERT_ADDRESS": ["bad]", "nas.example.test", "::1", "192.0.2.999"],
            "CERT_PORTS": ["", "0", "65536", "636,", "636,636", "ldap"],
            "CERT_SITES": ["bad name", "192.0.2.2", "a.test,a.test", "a.test:443"],
            "CERT_WARN_DAYS": ["0", "-1", "1.5", "14"],
            "CERT_CRIT_DAYS": ["0", "60", "61", "1.5"],
            "CA_WARN_DAYS": ["0", "-1", "1.5"],
            "CERT_INTERVAL": ["0", "9s", "hour"],
        }.items():
            for value in values:
                with self.subTest(key=key, value=value), redirect_stderr(io.StringIO()) as errors:
                    with self.assertRaises(SystemExit):
                        alert["cert_config"]({"CERT_HOST": "nas.example.test", key: value})
                    self.assertIn(key, errors.getvalue())
        with redirect_stderr(io.StringIO()) as errors, self.assertRaises(SystemExit):
            alert["cert_config"]({"CERT_HOST": "nas.example.test", "CERT_PORTS": "636,443",
                                  "CERT_SITES": "nas.example.test"})
        self.assertIn("CERT_SITES", errors.getvalue())


class SyslogConfig(unittest.TestCase):
    def test_duplicate_action_and_untagged_hosts(self):
        deleted = []
        updated = []

        def api(method, params, auth):
            if method == "action.get":
                ids = {alert["ACTION_NAME"]: "1", alert["LEGACY_ACTION_NAME"]: "2"}
                name = params["filter"]["name"]
                return [{"actionid": ids[name]}] if name in ids else []
            if method == "action.delete":
                deleted.extend(params)
            if method == "action.update":
                updated.append(params)
            if method == "mediatype.get":
                return [{"mediatypeid": "3"}] if params["filter"]["name"] == alert["MEDIA_NAME"] else []
            if method == "user.get":
                return [{"userid": "4", "medias": []}]
            if method == "host.get":
                return [{"hostid": "5", "tags": []}]

        section = alert["section_syslog"]
        with (patch.dict(section.__globals__, call=api, state=Mock(write=api)), redirect_stderr(io.StringIO()) as errors,
              redirect_stdout(io.StringIO())):
            section(None, {"SYSLOG_HOST": "192.0.2.2"})
        self.assertEqual(deleted, ["2"])
        self.assertEqual(updated[0]["actionid"], "1")
        self.assertFalse(any(c["conditiontype"] == "1" for c in updated[0]["filter"]["conditions"]))
        for host in ("Lab DNS", "Lab certificates"):
            self.assertIn(f"warning: syslog: {host} excluded", errors.getvalue())


if __name__ == "__main__":
    unittest.main()
