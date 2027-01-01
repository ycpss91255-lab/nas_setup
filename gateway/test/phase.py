import json
import os
import tempfile
import unittest
from datetime import datetime, timedelta
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from threading import Thread
from unittest.mock import Mock, call, patch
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
        self.csv = self.tmp / "nets.csv"
        self.csv.touch(mode=0o600)
        self.header = "網段,用途,申請人,日期,備註\r\n"
        self.csv.write_text(self.header + "198.51.100.0/24,,,,\n")
        self.conf = self.tmp / "conf"
        example = Path(r.__file__).with_name("corp-routes.conf.example").read_text()
        self.conf.write_text(example.replace("/etc/lab-split/corp-nets.csv", str(self.csv)))
        self.cfg = r.config(self.conf)
        self.cfg.update(MAX_ROUTES="2")

    def test_csv(self):
        self.csv.write_text(self.header + '192.0.2.1,"a,b",,,\r\n', encoding="utf-8-sig")
        cfg = r.config(self.conf)
        self.csv.unlink()
        self.assertEqual(r.fixed(cfg), [r.Net("192.0.2.1/32")])
        with self.assertRaises((ValueError, OSError)):
            r.config(self.conf)
        self.csv.mkdir()
        with self.assertRaises((ValueError, OSError)):
            r.config(self.conf)
        self.csv.rmdir()
        row = "192.0.2.1,,,,\n"
        for raw in ("", row, self.header, self.header + ",,,,", self.header + "192.0.2.1,,,",
                    self.header + "192.0.2.1,,,,,", self.header + "192.0.2.1/24,,,,",
                    self.header + row + "192.0.2.1/32,,,,",
                    self.header + "".join(f"192.0.2.{i},,,,\n" for i in range(61))):
            self.csv.write_text(raw)
            with self.subTest(raw=raw), self.assertRaises(ValueError):
                r.config(self.conf)
        self.csv.write_text(self.header + row)
        for mode in (0o620, 0o602):
            self.csv.chmod(mode)
            with self.assertRaises(ValueError):
                r.config(self.conf)

    def test_csv_keys(self):
        base = self.conf.read_text()
        for key in ("CORP_NETS", "EXTRA_ROUTES"):
            self.conf.write_text(base + key + "=\n")
            with self.assertRaisesRegex(ValueError, "CORP_NETS/EXTRA_ROUTES 已改用 CORP_NETS_FILE"):
                r.config(self.conf)
        self.conf.write_text(base.replace(str(self.csv), "nets.csv"))
        with self.assertRaises(ValueError):
            r.config(self.conf)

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
            r.install(self.conf, False)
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

    def test_sync_removed_while_waiting(self):
        script = self.tmp/"corp_routes.py"
        script.touch()
        with patch.multiple(r, __file__=str(script), CONF=self.conf, LOCK=self.tmp/"lock", STATE=self.tmp/"state", METRIC=self.tmp/"metric"), \
                patch.object(r.os, "geteuid", return_value=0), patch.object(r.sys, "argv", ["corp_routes.py", "sync"]), \
                patch.object(r.fcntl, "flock", side_effect=lambda *_: script.unlink()), patch.object(r, "sync") as sync:
            with self.assertRaises(SystemExit) as error:
                r.main()
            self.assertTrue(error.exception.code)
            sync.assert_not_called()
            self.assertFalse(r.STATE.exists())
            self.assertFalse(r.METRIC.exists())

    def uninstall(self, side_effect=None):
        names = ("corp_routes.py", "corp-routes.timer", "corp-routes.service", "state", "metric")
        with patch.multiple(r, SYSTEM=self.tmp, ROOT=self.tmp, CONF=self.tmp/"conf", LOCK=self.tmp/"lock", STATE=self.tmp/"state", METRIC=self.tmp/"metric"), \
                patch.object(r, "config", return_value=self.cfg), patch.object(r, "secret", return_value="test"), patch.object(r, "log"), \
                patch.object(r.os, "geteuid", return_value=0), patch.object(r.sys, "argv", ["corp_routes.py", "uninstall"]), patch("subprocess.run") as run:
            run.side_effect = side_effect
            try:
                r.main()
            finally:
                self.left = [n for n in names if (self.tmp/n).exists()]
        return [call.args[0] for call in run.call_args_list]

    def test_uninstall_reload_failure_then_rerun(self):
        self.router([])
        for name in ("corp_routes.py", "corp-routes.timer", "corp-routes.service"):
            (self.tmp/name).touch()
        with self.assertRaises(OSError):
            self.uninstall([None, None, OSError()])
        self.assertEqual(self.left, ["corp_routes.py"])
        self.assertEqual(self.uninstall(), [["systemctl", "daemon-reload"]])
        self.assertEqual(self.left, [])

    def test_uninstall_signature_mismatch(self):
        names = ("corp_routes.py", "corp-routes.timer", "corp-routes.service", "state", "metric")
        for name in names:
            (self.tmp/name).touch()
        for key in ("GW", "ROUTE_PREFIX"):
            old = self.cfg | {key: "old"}
            signature = [old["GW"], old["JUMP"], old["ROUTE_PREFIX"], []]
            (self.tmp/"state").write_text(json.dumps(dict(signature=signature)))
            run = Mock()
            with self.subTest(key=key), patch.object(r, "Router") as router:
                with self.assertRaisesRegex(SystemExit, "先改回原設定"):
                    self.uninstall(run)
                run.assert_not_called()
                router.assert_not_called()
                self.assertEqual(self.left, list(names))

    def test_uninstall_after_sync(self):
        server = self.router(["corp-old", "other", "corp-old2"])
        for name in ("corp_routes.py", "corp-routes.timer", "corp-routes.service", "state", "metric"):
            (self.tmp/name).write_text("{}")
        signature = [self.cfg["GW"], "old", self.cfg["ROUTE_PREFIX"], ["old"]]
        (self.tmp/"state").write_text(json.dumps(dict(signature=signature)))
        calls = self.uninstall()
        self.assertEqual([row["Name"] for row in server.rows], ["other"])
        self.assertTrue(server.done)
        self.assertEqual(self.left, [])
        self.assertIn("disable", calls[0])
        self.assertIn("daemon-reload", calls[-1])

    def test_uninstall_router_down_then_rerun(self):
        names = ("corp_routes.py", "corp-routes.timer", "corp-routes.service", "state", "metric")
        self.cfg.update(ROUTER_CACERT="", ROUTER_FPR="ab"*32, GW="http://127.0.0.1:9")
        for name in names:
            (self.tmp/name).write_text("{}")
        with self.assertRaises(Exception):
            self.uninstall()
        self.assertEqual(self.left, list(names))
        server = self.router(["corp-old", "other"])
        calls = self.uninstall()
        self.assertEqual(calls, [["systemctl", "disable", "--now", "corp-routes.timer"],
                                 ["systemctl", "stop", "corp-routes.service"], ["systemctl", "daemon-reload"]])
        self.assertEqual([row["Name"] for row in server.rows], ["other"])
        self.assertEqual(self.left, [])

    def test_uninstall_idempotent(self):
        server = self.router(["other"])
        calls = self.uninstall()
        self.assertEqual([row["Name"] for row in server.rows], ["other"])
        self.assertEqual(self.left, [])
        self.assertEqual(calls, [["systemctl", "daemon-reload"]])

    def logger_call(self, level, message):
        return call(["logger", "-t", "corp-routes", "-p", f"daemon.{level}", message], check=True)

    def check_sequence(self, steps):
        expected = []
        with patch.multiple(r, STATE=self.tmp/"state", METRIC=self.tmp/"metric"), patch.object(r, "sync") as sync, patch("subprocess.run") as run, patch("time.time") as clock:
            since = None
            for minute, (threshold, count, level) in enumerate(steps):
                now = datetime(2026, 1, 2, 3, 4) + timedelta(minutes=minute)
                if since is None:
                    since = now
                clock.return_value = now.timestamp()
                self.cfg["FAIL_ALERT"] = str(threshold)
                sync.side_effect = ValueError if count else None
                if count:
                    with self.assertRaises(r.SyncFailure):
                        r.track(self.cfg)
                    self.assertEqual(json.loads(r.STATE.read_text())["since"], int(since.timestamp()))
                    message = f"路由同步連續失敗 {count} 次"
                    if level == "err":
                        message = f"Corp routes sync failing: {count} failures in a row since {since:%Y-%m-%d %H:%M}."
                else:
                    r.track(self.cfg)
                    self.assertNotIn("since", json.loads(r.STATE.read_text()))
                    message = "路由同步已恢復"
                    if level == "err":
                        message = f"Corp routes sync recovered at {now:%Y-%m-%d %H:%M} (failing since {since:%Y-%m-%d %H:%M})."
                    since = None
                if level:
                    expected.append(self.logger_call(level, message))
                self.assertIn(f"corp_routes_consecutive_failures {count}\n", r.METRIC.read_text())
                self.assertEqual(run.call_args_list, expected)

    def test_failure(self):
        self.check_sequence([(2, 1, "info"), (2, 2, "err"), (2, 3, "info"),
                             (2, 0, "err"), (2, 0, None), (2, 1, "info"), (2, 2, "err")])

    def test_quiet_success(self):
        self.check_sequence([(2, 0, None), (2, 0, None)])

    def test_early_recovery(self):
        self.check_sequence([(2, 1, "info"), (2, 0, "info"), (2, 1, "info")])

    def test_lower_threshold(self):
        self.check_sequence([(4, 1, "info"), (4, 2, "info"), (1, 3, "err"), (1, 4, "info")])

    def test_raise_threshold(self):
        self.check_sequence([(1, 1, "err"), (3, 2, "info"), (3, 3, "info")])

    def test_corrupt_state(self):
        bad_numbers = (-1, True, 1.5, "1", None)
        invalid = ["{", "[]", "{}", '{"failures": 0, "alerted": true}']
        for key in ("failures", "count", "success", "since"):
            invalid.extend(json.dumps({"failures": 1, key: value}) for value in bad_numbers)
        invalid.append(json.dumps(dict(failures=1, since=10**30)))
        invalid.extend(json.dumps(dict(failures=1, alerted=value)) for value in (0, 1, "false", None))
        ip = "192.0.2.1"
        for seen in (None, [], {"invalid": {"last": 1}}, {"::1": {"last": 1}}, {ip: []}, {ip: {}}):
            invalid.append(json.dumps(dict(failures=1, seen=seen)))
        for key in ("last", "first", "missing"):
            for value in bad_numbers:
                invalid.append(json.dumps(dict(failures=1, seen={ip: {"last": 1, key: value}})))
        with patch.multiple(r, STATE=self.tmp/"state", METRIC=self.tmp/"metric"):
            for raw in invalid:
                with self.subTest(raw=raw), patch.object(r, "sync") as sync, patch("subprocess.run") as run:
                    r.STATE.write_text(raw)
                    r.track(self.cfg)
                    sync.assert_called_once()
                    self.assertEqual(run.call_args_list, [self.logger_call("warning", "狀態檔損毀已重建")])
                    self.assertEqual(json.loads(r.STATE.read_text()), dict(failures=0, alerted=False))

    def test_valid_state(self):
        state = self.tmp/"state"
        data = dict(failures=0, alerted=False, count=0, success=0,
                    seen={"192.0.2.1": dict(last=0), "192.0.2.2": dict(first=0, last=1, missing=2)})
        state.write_text(json.dumps(data))
        self.check_sequence([(2, 0, None)])
        self.assertEqual(json.loads(state.read_text()), data)

    def test_alert_after_rebuild(self):
        self.cfg["FAIL_ALERT"] = "2"
        with patch.multiple(r, STATE=self.tmp/"state", METRIC=self.tmp/"metric"), patch.object(r, "sync", side_effect=ValueError), patch("subprocess.run") as run:
            r.STATE.write_text('{"failures": 0, "alerted": true}')
            with patch("time.time", return_value=datetime(2026, 1, 2, 3, 4).timestamp()):
                for _ in range(2):
                    with self.assertRaises(r.SyncFailure):
                        r.track(self.cfg)
            self.assertEqual(run.call_args_list, [
                self.logger_call("warning", "狀態檔損毀已重建"),
                self.logger_call("info", "路由同步連續失敗 1 次"),
                self.logger_call("err", "Corp routes sync failing: 2 failures in a row since 2026-01-02 03:04."),
            ])

    def test_legacy_state(self):
        state = self.tmp/"state"
        state.write_text('{"failures": 5}')
        self.check_sequence([(2, 6, "err")])
        self.assertIs(json.loads(state.read_text())["alerted"], True)

    def test_legacy_alerted_recovery(self):
        state = self.tmp/"state"
        state.write_text('{"failures": 5, "alerted": true, "count": 7}')
        self.check_sequence([(5, 0, "err"), (5, 0, None)])
        self.assertEqual(json.loads(state.read_text()), dict(failures=0, alerted=False, count=7))

    def test_alert_waits_until_state_is_saved(self):
        now = datetime(2026, 1, 2, 3, 15).timestamp()
        since = int(datetime(2026, 1, 2, 3, 4).timestamp())
        cases = (
            (dict(failures=4, alerted=False, since=since), ValueError, r.SyncFailure,
             "Corp routes sync failing: 5 failures in a row since 2026-01-02 03:04."),
            (dict(failures=5, alerted=True, since=since), None, None,
             "Corp routes sync recovered at 2026-01-02 03:15 (failing since 2026-01-02 03:04)."),
        )
        self.cfg["FAIL_ALERT"] = "5"
        for state, failure, raised, message in cases:
            with self.subTest(message=message), patch.multiple(r, STATE=self.tmp/"state", METRIC=self.tmp/"metric"), patch.object(r, "sync", side_effect=failure), patch("subprocess.run") as run, patch("time.time", return_value=now):
                r.STATE.write_text(json.dumps(state))
                with patch("os.replace", side_effect=OSError):
                    for _ in range(3):
                        with self.assertRaises(OSError):
                            r.track(self.cfg)
                run.assert_not_called()
                for _ in range(2):
                    if raised:
                        with self.assertRaises(raised):
                            r.track(self.cfg)
                    else:
                        r.track(self.cfg)
                self.assertEqual([c for c in run.call_args_list if c.args[0][4] == "daemon.err"], [self.logger_call("err", message)])

    def test_write_order(self):
        path = self.tmp/"state"
        calls = Mock()
        with patch("os.fchmod", calls.fchmod), patch("os.fsync", calls.fsync), patch("os.replace", calls.replace):
            r.write(path, "{}", 0o600)
        fd = calls.fsync.call_args.args[0]
        self.assertEqual(calls.mock_calls, [
            call.fchmod(fd, 0o600), call.fsync(fd), call.replace(path.with_suffix(".tmp"), path),
        ])

    def test_state_read_error(self):
        with patch.multiple(r, STATE=self.tmp/"state", METRIC=self.tmp/"metric"), patch.object(r, "sync") as sync, patch("subprocess.run") as run:
            r.STATE.write_text("{}")
            with patch.object(Path, "read_text", side_effect=OSError):
                r.track(self.cfg)
            sync.assert_called_once()
            self.assertEqual(run.call_args_list, [self.logger_call("warning", "狀態檔損毀已重建")])
            self.assertEqual(json.loads(r.STATE.read_text()), dict(failures=0, alerted=False))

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
            self.assertEqual(run.call_args_list, [self.logger_call("info", "路由同步已恢復")])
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
