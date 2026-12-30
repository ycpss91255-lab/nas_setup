import json
import os
import tempfile
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from threading import Thread
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit
import corp_routes as r
import cutover as c
import renew_leases as l


class Router(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        s = self.server
        url = urlsplit(self.path)
        q = parse_qs(url.query)
        data = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if url.path == "/UserLogin":
            assert json.loads(data)["Input_Passwd"] == "dGVzdA=="
        else:
            assert self.headers["Cookie"] == "sid=ok"
            assert self.headers["CSRFToken"] == str(s.key)
            if self.command != "GET":
                assert q["sessionkey"] == [str(s.key)]
                s.key += 1
                if self.command == "DELETE":
                    index = int(q["Index"][0])
                    s.deleted.append(index)
                    s.rows.pop(index - 1)
                elif "Logout" in url.path:
                    s.done = True
                else:
                    s.rows.append(json.loads(data))
        self.send_response(200)
        self.send_header("Set-Cookie", "sid=ok; Path=/")
        self.end_headers()
        rows = [dict(row, Index=i) for i, row in enumerate(s.rows, 1)]
        self.wfile.write(json.dumps(dict(sessionkey=str(s.key), Object=rows)).encode())

    do_POST = do_DELETE = do_GET


class Phase(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=os.getcwd())
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.cfg = r.config(Path(r.__file__).with_name("corp-routes.conf.example"))
        self.cfg.update(MAX_ROUTES="2", EXTRA_ROUTES="")

    def test_http(self):
        server = HTTPServer(("127.0.0.1", 0), Router)
        server.rows = [dict(Name=n) for n in ("corp-old", "other", "corp-old2")]
        server.deleted, server.key, server.done = [], 1, False
        Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.cfg.update(ROUTER_CACERT="", ROUTER_FPR="ab"*32)
        self.cfg["GW"] = "http://127.0.0.1:" + str(server.server_port)
        with patch.object(r, "secret", return_value="test"), patch.object(r, "log"):
            with r.Router(self.cfg) as api:
                r.reconcile(api, self.cfg, ["198.51.100.0/24"])
        self.assertEqual(server.deleted, [3, 1])
        self.assertEqual(server.rows[0]["Name"], "other")
        self.assertTrue(server.done)

    def test_grace(self):
        seen = {}
        ip = str(r.IP(0x0a000001))
        newer = str(r.IP(0x0a000002))
        with patch.object(r, "log") as log:
            r.desired(self.cfg, seen, [ip, "203.0.113.4"], 1)
            self.assertIn(ip + "/32", r.desired(self.cfg, seen, [], 5))
            self.assertEqual(set(r.desired(self.cfg, seen, [newer], 6)), {newer + "/32", "198.51.100.0/24"})
            self.assertTrue(log.called)
            self.assertIn(ip, log.call_args.args[0])
            self.assertIn(newer + "/32", r.desired(self.cfg, seen, [], 7))
            self.assertEqual(r.desired(self.cfg, seen, [], 4000), ["198.51.100.0/24"])

    def test_membership(self):
        seen = {}
        self.cfg.update(LAB_NET="192.0.2.0/25", GW="192.0.2.130", JUMP="192.0.2.131")
        ip = "192.0.2.132"
        with patch.object(r, "PRIVATE", [r.Net("192.0.2.0/24")]):
            for now in (1, 4000):
                r.desired(self.cfg, seen, ["192.0.2.2", self.cfg["GW"], self.cfg["JUMP"], ip], now)
                self.assertEqual(list(seen), [ip])
            for now in (8000, 11599):
                self.assertIn(ip + "/32", r.desired(self.cfg, seen, [], now))
            r.desired(self.cfg, seen, [ip], 11600)
            self.assertIn(ip + "/32", r.desired(self.cfg, seen, [], 16000))
            self.assertNotIn(ip + "/32", r.desired(self.cfg, seen, [], 19600))

    def test_service(self):
        with patch.multiple(r, SYSTEM=self.tmp, ROOT=self.tmp, CONF=self.tmp/"installed"), patch("subprocess.run"):
            r.install(Path(r.__file__).with_name("corp-routes.conf.example"), False)
            self.assertIn("SuccessExitStatus=75", (self.tmp/"corp-routes.service").read_text())

    def router(self, rows):
        server = HTTPServer(("127.0.0.1", 0), Router)
        server.rows = [dict(Name=n) for n in rows]
        server.deleted, server.key, server.done = [], 1, False
        Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.cfg.update(ROUTER_CACERT="", ROUTER_FPR="ab"*32)
        self.cfg["GW"] = "http://127.0.0.1:" + str(server.server_port)
        return server

    def uninstall(self):
        names = ("corp_routes.py", "corp-routes.timer", "corp-routes.service", "state", "metric")
        with patch.multiple(r, SYSTEM=self.tmp, ROOT=self.tmp, CONF=self.tmp/"conf", LOCK=self.tmp/"lock", STATE=self.tmp/"state", METRIC=self.tmp/"metric"), \
                patch.object(r, "config", return_value=self.cfg), patch.object(r, "secret", return_value="test"), patch.object(r, "log"), \
                patch.object(r.os, "geteuid", return_value=0), patch.object(r.sys, "argv", ["corp_routes.py", "uninstall"]), patch("subprocess.run") as run:
            try:
                r.main()
            finally:
                self.left = [n for n in names if (self.tmp/n).exists()]
        return [call.args[0] for call in run.call_args_list]

    def test_uninstall_after_sync(self):
        server = self.router(["corp-old", "other", "corp-old2"])
        for name in ("corp_routes.py", "corp-routes.timer", "corp-routes.service", "state", "metric"):
            (self.tmp/name).write_text("{}")
        calls = self.uninstall()
        self.assertEqual([row["Name"] for row in server.rows], ["other"])
        self.assertTrue(server.done)
        self.assertEqual(self.left, [])
        self.assertIn("disable", calls[0])
        self.assertIn("daemon-reload", calls[-1])

    def test_uninstall_router_down_keeps_script(self):
        self.cfg.update(ROUTER_CACERT="", ROUTER_FPR="ab"*32, GW="http://127.0.0.1:9")
        for name in ("corp_routes.py", "corp-routes.timer", "corp-routes.service", "state", "metric"):
            (self.tmp/name).write_text("{}")
        with self.assertRaises(Exception):
            self.uninstall()
        self.assertIn("corp_routes.py", self.left)
        self.assertIn("state", self.left)

    def test_uninstall_idempotent(self):
        server = self.router(["other"])
        calls = self.uninstall()
        self.assertEqual([row["Name"] for row in server.rows], ["other"])
        self.assertEqual(self.left, [])
        self.assertEqual(calls, [["systemctl", "daemon-reload"]])

    def test_failure(self):
        with patch.object(r, "STATE", self.tmp/"state"), patch.object(r, "METRIC", self.tmp/"metric"), patch.object(r, "sync", side_effect=ValueError), patch("subprocess.run") as run:
            for _ in range(5):
                with self.assertRaises(ValueError):
                    r.track(self.cfg)
            self.assertIn("corp_routes_consecutive_failures 5", r.METRIC.read_text())
            self.assertEqual(sum("daemon.warning" in call.args[0] for call in run.call_args_list), 1)
            for call in run.call_args_list:
                self.assertIn(call.args[0][-2], ("daemon.info", "daemon.warning"))

    def test_cached_and_forced_sync(self):
        empty = json.dumps({"nftables": [{"set": {"elem": []}}]})
        ip = str(r.IP(0x0a000001))
        state = dict(seen={ip: dict(first=5, last=10)})
        with patch("subprocess.check_output", return_value=empty), patch("subprocess.run") as nft, patch.object(r, "Router") as router, patch.object(r, "reconcile"):
            r.sync(self.cfg, state, 11)
            nft.assert_not_called()
            self.assertIn(ip + "/32", state["signature"][-1])
            r.sync(self.cfg, state, 12)
            self.assertEqual(router.call_count, 1)
            r.sync(self.cfg, state, 3611)
            self.assertEqual(router.call_count, 2)
            self.assertFalse(state["seen"])
            r.sync(self.cfg, state, 7212)
            self.assertEqual(router.call_count, 3)
            r.sync(self.cfg, state, 7213, full=True)
            self.assertEqual(router.call_count, 4)

    def test_trust(self):
        self.cfg.update(ROUTER_CACERT="", ROUTER_FPR="")
        with self.assertRaises(ValueError):
            r.Router(self.cfg)
        self.cfg["ROUTER_FPR"] = ":".join(["ab"] * 32)
        from unittest.mock import MagicMock
        sock = MagicMock()
        with patch("http.client.HTTPSConnection.connect", lambda con: setattr(con, "sock", sock)):
            sock.getpeercert.return_value = b"wrong"
            with self.assertRaises((r.ssl.SSLError, OSError)):
                r.Router(self.cfg).call("POST", body={"password":"test"})
            sock.sendall.assert_not_called()

    def test_recovery(self):
        with patch.object(r, "STATE", self.tmp/"state"), patch.object(r, "METRIC", self.tmp/"metric"), patch.object(r, "sync"), patch("subprocess.run") as run:
            r.STATE.write_text('{"failures": 5}')
            r.track(self.cfg)
            self.assertIn("daemon.info", run.call_args.args[0])
            self.assertIn("corp_routes_sync_ok 1", r.METRIC.read_text())
            self.assertIn("corp_routes_consecutive_failures 0", r.METRIC.read_text())

    def test_sudo(self):
        key = self.tmp / "sudo"
        key.write_text("password-test")
        key.chmod(0o644)
        with self.assertRaises(ValueError):
            l.credential(dict(SUDO_PW_FILE=key))
        key.chmod(0o600)
        with patch("subprocess.run") as run:
            run.return_value.returncode = 0
            run.return_value.stdout = b""
            l.ssh(dict(SUDO_PW_FILE=key), "test", ["sh", "-c", l.RENEW], True)
            command = run.call_args.args[0]
            self.assertNotIn("password-test", str(command))
            self.assertIn("sudo -k -S -p ''", command[-1])
            self.assertEqual(run.call_args.kwargs["input"], b"password-test\n")

    def test_alias(self):
        raw = "192.0.2.1 gw2 gw # gw\n192.0.2.4 sim\n"
        result = c.move_alias(raw, "gw", "192.0.2.1", "192.0.2.4")
        self.assertEqual(result.splitlines()[0].split(), ["192.0.2.1", "gw2", "#", "gw"])
        self.assertIn("sim gw", result)

    def test_steps(self):
        steps = []
        def execute(step):
            steps.append(step)
            if step == "nas":
                raise c.Failure("錯誤")
        with self.assertRaises(c.Failure):
            c.sequence("cutover", execute)
        self.assertEqual(steps, "sync preflight login apply dhcp nas".split())
        steps.clear()
        with self.assertRaisesRegex(c.Failure, "nas"):
            c.sequence("rollback", execute)
        self.assertEqual(steps, "strict-off nas dhcp dns rollback renew".split())

    def test_offline(self):
        with patch.object(l, "ssh", side_effect=ConnectionError):
            rows = [("test", "test")]
            self.assertEqual(l.batch(dict(LAB_NET="192.0.2.0/24"), rows, "verify"), {"test": "待驗證"})
            self.assertEqual(l.batch(dict(LAB_NET="192.0.2.0/24"), rows, "verify", required={"test"}), {"test": "失敗"})

    def test_lab(self):
        cfg = dict(LAB_NET="192.0.2.0/24", GW="192.0.2.4", PROBE_IP="203.0.113.4")
        row = dict(ifname="lab", addr_info=[dict(local="192.0.2.20")])
        routes = "default via 203.0.113.1 dev wan\ndefault via 192.0.2.4 dev lab"
        with patch.object(l, "ssh", side_effect=[json.dumps([row]), routes, "203.0.113.4 via 192.0.2.4 dev lab src 192.0.2.20"]):
            self.assertEqual(l.batch(cfg, [("test", "test")], "verify", True), {"test":"成功"})
        with patch.object(l, "ssh", return_value=json.dumps([row, row])):
            with self.assertRaises(ValueError):
                l.lab(cfg, "test")
        with patch.object(l, "ssh", side_effect=[json.dumps([row]), "default via 192.0.2.4 dev lab", "203.0.113.4 via 192.0.2.4 dev lab src 192.0.2.21"]):
            self.assertEqual(l.batch(cfg, [("test", "test")], "verify", True), {"test":"失敗"})


if __name__ == "__main__":
    unittest.main()
