import tempfile
import unittest
from unittest.mock import patch
import jump_gateway as j


class Jump(unittest.TestCase):
    def setUp(self):
        self.cfg = j.config(j.Path(j.__file__).with_name("jump-gateway.conf.example"))
        self.cfg.update(LAB_IF="lab", CORP_NETPLAN="none")

        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = j.Path(tmp.name)
        paths = patch.multiple(j, create=True, UPLINK=root/"uplink", DISPATCH=root/"dispatcher",
                               UNIT=root/"unit", SYSTEM=root, STATE=root/"state", NETPLAN=root,
                               SYSCTL=root/"sysctl", RESOLVED=root/"resolved")
        paths.start()
        self.addCleanup(paths.stop)

    def test_monitor(self):
        original = "UPLINK_IF=wlan0\nOTHER=value\n"
        j.UPLINK.write_text(original)
        calls = []
        def command(*args, **kwargs):
            calls.append(args)
            if args[-1] == "--active":
                return "mobile"
            if "down" in args:
                self.assertIn(("systemctl", "stop", j.PROBE_TIMER), calls)
                self.assertIn("UPLINK_IF=lab", j.dropin(self.cfg).read_text())
                self.assertEqual(j.UPLINK.read_text(), original)
                raise RuntimeError
            return ""
        with patch.object(j, "run", side_effect=command), patch.object(j, "default"), patch.object(j, "profiles"):
            with self.assertRaises(RuntimeError):
                j.apply(dict(self.cfg, SETTLE_SEC="0"))
            self.assertEqual(j.UPLINK.read_text(), original)
            self.assertFalse(j.dropin(self.cfg).exists())
            self.assertIn(("systemctl", "disable", "--now", "corp-routes.timer"), calls)

    def test_apply_preserves_defaults(self):
        original = b"UPLINK_IF=wlan0\nOTHER=value\n"
        j.UPLINK.write_bytes(original)
        with patch.object(j, "run", return_value="0"), patch.object(j, "settings", return_value="no"), \
                patch.object(j, "default"), patch.object(j, "verify"), patch.object(j, "applied"):
            j.apply(dict(self.cfg, SETTLE_SEC="0"))
            self.assertEqual(j.UPLINK.read_bytes(), original)
            self.assertIn("Environment=UPLINK_IF=lab", j.dropin(self.cfg).read_text())

    def test_restore_defaults(self):
        for changed in (False, True):
            with self.subTest(changed=changed), patch.object(j, "run", return_value="") as run:
                j.UPLINK.write_text("UPLINK_IF=wlan0")
                j.snapshot(self.cfg)
                if changed:
                    j.UPLINK.write_text("UPLINK_IF=lab")
                run.reset_mock()
                with patch.object(j.shutil, "copy2", wraps=j.shutil.copy2) as copy:
                    j.rollback(self.cfg)
                    self.assertEqual(copy.called, changed)
                self.assertEqual(j.UPLINK.read_text(), "UPLINK_IF=wlan0")
                calls = [c.args for c in run.call_args_list]
                restart = ("systemctl", "restart", "lab-split.service")
                self.assertEqual(restart in calls, changed)
                if changed:
                    self.assertLess(calls.index(restart), calls.index(("nft", "list", "table", "inet", "lab_split")))

    def test_missing_units(self):
        def command(*args, **kwargs):
            if args[1] == "show":
                return "not-found"
            if args[1] in ("disable", "stop", "start"):
                raise ValueError("unit 不存在")
            return ""
        j.UNIT.touch()
        with patch.object(j, "run", side_effect=command):
            j.rollback(self.cfg)
            self.assertFalse(j.UNIT.exists())
            j.snapshot(self.cfg)
            j.rollback(self.cfg)

    def test_stop_failure(self):
        def command(*args, **kwargs):
            if args[1] == "disable":
                raise ValueError("無法停用")
            return "loaded" if args[1] == "show" else ""
        with patch.object(j, "run", side_effect=command), self.assertRaisesRegex(ValueError, "無法停用"):
            j.rollback(self.cfg)

    def test_load_without_device(self):
        with patch.object(j.sys, "argv", ["jump", "load"]), patch.object(j, "config", return_value=self.cfg), \
                patch.object(j.os, "geteuid", return_value=0), patch.object(j.Path, "glob", return_value=[]), \
                patch.object(j, "strict") as strict, self.assertLogs(level="WARNING"):
            j.main()
            strict.assert_not_called()

    def test_hotspot_routes(self):
        before = "default via 192.0.2.1 dev wifi src 192.0.2.2 metric 600"
        with patch.object(j, "run", return_value=""), patch.object(j, "active", return_value=True), \
                patch.object(j, "defaults", return_value=before) as routes:
            j.snapshot(self.cfg)
            for old, new in (("600", "601"), ("wifi", "lab"), ("192.0.2.1", "192.0.2.3")):
                routes.return_value = before.replace(old, new)
                with self.assertRaisesRegex(ValueError, "預設路由"):
                    j.rollback(self.cfg)
            routes.return_value = before.replace("192.0.2.2", "192.0.2.4")
            j.rollback(self.cfg)

    def test_dispatch(self):
        j.STATE.mkdir()
        with patch.object(j, "run", return_value="reject"), patch.object(j, "default"), patch.object(j, "applied"):
            j.enable(self.cfg)
            self.assertTrue(j.os.access(j.DISPATCH, j.os.X_OK))
            script = j.DISPATCH.read_text().replace("/sys/class/net", str(j.STATE)).replace("exec systemctl", "echo")
            for dev, mac, event, restart in (("usb2", self.cfg["LAB_MAC"], "up", True),
                                             ("usb2", self.cfg["LAB_MAC"], "down", False),
                                             ("usb3", "02:00:00:00:00:02", "up", False)):
                (j.STATE / dev).mkdir(exist_ok=True)
                (j.STATE / dev / "address").write_text(mac)
                output = j.subprocess.check_output(["sh", "-c", script, "_", dev, event], text=True)
                self.assertEqual(output.strip(), "--no-block restart unit" if restart else "")
            missing = j.subprocess.run(["sh", "-c", script, "_", "gone", "up"], capture_output=True, check=True)
            self.assertEqual((missing.stdout, missing.stderr), (b"", b""))
            j.strict_off()
            self.assertFalse(j.DISPATCH.exists())

    def test_shared(self):
        cfg = self.cfg
        raw = j.run("nmcli", "--offline", "con", "add", "type", "ethernet", "ifname", "lab",
                    "ipv4.method", "shared", "ipv4.addresses", "192.0.2.1/24", *j.options(j.target(cfg)))
        self.assertIn(cfg["GW"], raw)
        self.assertIn("route-metric=40", raw)
        cmd = ["nmcli", "--offline", "con", "modify", "ipv4.dns", cfg["JUMP_DNS"]]
        def modify(profile):
            return j.subprocess.run(cmd, input=profile, text=True, capture_output=True,
                                    env=dict(j.os.environ, LC_ALL="C"), timeout=75)
        shared = modify(raw)
        self.assertNotEqual(shared.returncode, 0)
        self.assertIn("not allowed for 'method=shared'", shared.stderr)
        manual = modify(raw.replace("method=shared", "method=manual"))
        self.assertEqual(manual.returncode, 0, manual.stderr)
        self.assertIn(cfg["JUMP_DNS"], manual.stdout)

    def test_metric_and_link(self):
        with patch.object(j, "run", return_value="default via 192.0.2.4 dev lab metric 400"):
            with self.assertRaises(ValueError):
                j.default(self.cfg)
            with self.assertRaises(ValueError):
                j.names(self.cfg)

    def run_confirm(self, cfg):
        with patch("sys.argv", ["jump-gateway", "confirm"]), patch.object(j, "config", return_value=cfg), \
                patch.object(j.os, "geteuid", return_value=0), patch("builtins.open"), patch.object(j.fcntl, "flock"):
            j.main()

    def test_confirm_backfills_marker_when_timer_inactive(self):
        j.STATE.mkdir()
        (j.STATE / "applied").touch()
        with patch.object(j, "run", return_value="inactive"), patch.object(j, "verify") as verify:
            j.backfill(self.cfg)
        verify.assert_called_once_with(self.cfg, False)
        self.assertTrue((j.STATE / "confirmed").exists())

    def test_confirm_backfill_refuses_when_live_state_not_applied(self):
        j.STATE.mkdir()
        (j.STATE / "applied").touch()
        with patch.object(j, "run", return_value="inactive"), \
                patch.object(j, "verify", side_effect=ValueError("預設路由沒有生效")):
            with self.assertRaisesRegex(ValueError, "預設路由"):
                j.backfill(self.cfg)
        self.assertFalse((j.STATE / "confirmed").exists())

    def test_confirm_backfill_refuses_while_rollback_runs(self):
        j.STATE.mkdir()
        (j.STATE / "applied").touch()
        state = {j.TIMER + ".timer": "inactive", j.TIMER + ".service": "activating"}
        with patch.object(j, "run", side_effect=lambda *a, **k: state[a[-1]] if a[:2] == ("systemctl", "is-active") else ""), \
                patch.object(j, "verify") as verify:
            with self.assertRaisesRegex(ValueError, "跳板機已還原或計時器異常"):
                j.backfill(self.cfg)
        verify.assert_not_called()
        self.assertFalse((j.STATE / "confirmed").exists())

    def test_confirm_backfill_requires_applied_marker(self):
        j.STATE.mkdir()
        with patch.object(j, "run", return_value="inactive"), patch.object(j, "verify") as verify:
            with self.assertRaisesRegex(ValueError, "跳板機已還原或計時器異常"):
                j.backfill(self.cfg)
        verify.assert_not_called()
        self.assertFalse((j.STATE / "confirmed").exists())

    def test_confirm_requires_applied_marker(self):
        j.STATE.mkdir()
        with patch.object(j, "run", return_value="inactive"):
            with self.assertRaisesRegex(ValueError, "跳板機已還原或計時器異常"):
                self.run_confirm(self.cfg)
        self.assertFalse((j.STATE / "confirmed").exists())

    def test_protected_before_confirm_after_confirm_and_reapply(self):
        self.check_reapply(rollback=True)

    def test_reapply_after_confirm_without_rollback(self):
        self.check_reapply(rollback=False)

    def test_reapply_after_rollback_waiting_for_hotspot(self):
        self.check_reapply(rollback=True, hotspot=True)

    def check_reapply(self, rollback, hotspot=False):
        cfg = dict(self.cfg, SETTLE_SEC="0")
        marker = j.STATE / "confirmed"

        def command(*args, **kwargs):
            if args[:3] == ("ip", "route", "get"):
                if args[-1] == cfg["PROBE_IP"]:
                    return f"via {cfg['GW']} dev {cfg['LAB_IF']}"
                return "dev " + cfg["CORP_IF"]
            if args[:2] == ("systemctl", "is-active"):
                return "active"
            if args[:2] == ("systemctl", "show"):
                return "waiting" if "SubState" in args else "0"
            return ""

        dns = ["Global: " + cfg["JUMP_DNS"], "Global: ~."]
        with patch.object(j, "run", side_effect=command), patch.object(j, "settings", return_value="no"), \
                patch.object(j, "default"), patch.object(j, "profiles"), patch.object(j, "names"), \
                patch.object(j, "global_dns", return_value=dns):
            with patch.object(j, "active", return_value=hotspot):
                j.snapshot(cfg)
            snapshot = j.STATE.resolve()
            j.apply(cfg)
            j.UPLINK.write_text("OTHER=value")
            with self.assertRaisesRegex(ValueError, "受保護"):
                j.verify(cfg)
            j.UPLINK.unlink()
            self.run_confirm(cfg)
            j.UPLINK.write_text("OTHER=value")
            j.verify(cfg)
            self.assertTrue(marker.exists())
            if rollback:
                if hotspot:
                    with self.assertRaisesRegex(ValueError, "等待手機熱點"):
                        j.rollback(cfg)
                    self.assertEqual(j.STATE.resolve(), snapshot)
                else:
                    j.rollback(cfg)
                    self.assertFalse(j.STATE.exists())
                self.assertFalse(j.UPLINK.exists())
                self.assertFalse((snapshot / "confirmed").exists())
            else:
                j.UPLINK.unlink()
            j.apply(cfg)
            if hotspot or not rollback:
                self.assertEqual(j.STATE.resolve(), snapshot)
            self.assertFalse(marker.exists())
            j.UPLINK.write_text("OTHER=value")
            with self.assertRaisesRegex(ValueError, "受保護"):
                j.verify(cfg)

    def test_hashes(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(j, "NETPLAN", j.Path(tmp)), patch.object(j, "run", return_value=""), patch.object(j, "settings", side_effect=lambda con, key: con):
            for name in ("lab", "mobile", "other"):
                (j.NETPLAN / f"90-NM-{name}.yaml").touch()
            keys = j.protected(self.cfg)
            j.UPLINK.touch()
            self.assertNotEqual(keys, j.protected(self.cfg))
            empty = j.protected(self.cfg)
            j.UPLINK.write_text("UPLINK_IF=lab")
            self.assertNotEqual(empty, j.protected(self.cfg))
            self.assertEqual([j.Path(k).name for k in keys if k.endswith(".yaml")], ["90-NM-other.yaml"])

    def test_wrong_policy(self):
        cfg = dict(self.cfg, CORP_NETPLAN="example.yaml")
        with patch.object(j, "run", side_effect=["215: from all lookup 217", "default dev eth0 table 217"]):
            with self.assertRaises(ValueError):
                j.policy(cfg, True)

    def test_resolved(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(j, "RESOLVED", j.Path(tmp)/"drop"/"test.conf"), patch.object(j, "run") as run:
            mask = j.os.umask(0o077)
            try:
                j.resolved(self.cfg)
            finally:
                j.os.umask(mask)
            self.assertTrue(j.RESOLVED.parent.stat().st_mode & 1)
            self.assertTrue(j.RESOLVED.stat().st_mode & 4)
            self.assertIn("DNS=203.0.113.53", j.RESOLVED.read_text())
            run.assert_called_with("systemctl", "restart", "systemd-resolved")

    def test_policy(self):
        mark = dict(mark=1, table=216)
        other = dict(to="default", table=216)
        eth = {"routes": [other, dict(to="default", table=217)],
               "routing-policy": [mark, {"from": "198.51.100.3/32", "table": 217, "priority": 215}]}
        doc = dict(network=dict(ethernets=dict(corp=eth)))
        j.strip_policy(doc, dict(CORP_ADDR="198.51.100.3", CORP_SRC_RULE_PRIORITY="215", CORP_SRC_TABLE="217", CORP_IF="corp"))
        self.assertEqual(eth, {"routes": [other], "routing-policy": [mark]})

    def test_missing_default(self):
        with patch.object(j, "run", return_value="") as run, patch.object(j, "snapshot"), patch.object(j, "rollback") as rollback:
            cfg = j.config(j.Path(j.__file__).with_name("jump-gateway.conf.example"))
            cfg.update(LAB_IF="lab", CORP_NETPLAN="none", SETTLE_SEC="0")
            with self.assertRaisesRegex(Exception, "預設"):
                j.apply(cfg)
            rollback.assert_called_once()
            for call in run.call_args_list:
                self.assertNotIn(call.args[0], ("sshd", "nft"))

    def test_restore(self):
        cfg = j.config(j.Path(j.__file__).with_name("jump-gateway.conf.example"))
        cfg["LAB_IF"] = "lab"
        with tempfile.TemporaryDirectory(dir=j.Path.cwd()) as tmp:
            root = j.Path(tmp)
            path = root / "company.yaml"
            cfg["CORP_NETPLAN"] = str(path)
            original = """network:
  ethernets:
    eth0:
      routes:
        - {to: default, table: 217}
        - {to: default, table: 216}
      routing-policy:
        - {from: 198.51.100.3, table: 217, priority: 215}
        - {mark: 1, table: 216}
"""
            path.write_text(original)
            def command(*args, **kwargs):
                if args[:2] == ("ip", "rule"):
                    return "215: from 198.51.100.3 lookup 217" if path.read_text() == original else ""
                if args[:2] == ("ip", "route"):
                    return "default dev eth0 table 217" if path.read_text() == original else ""
                if args[0] == "nft":
                    self.assertEqual(args[1], "list")
                if args[0] == "sshd":
                    self.assertEqual(args[1:], ("-T",))
                return ""
            with patch.multiple(j, RESOLVED=root/"resolved", STATE=root/"state", NETPLAN=root, SYSTEM=root, SYSCTL=root/"sysctl", UNIT=root/"unit"), patch.object(j, "run", side_effect=command):
                j.snapshot(cfg)
                directory = j.STATE.resolve()
                j.netplan(cfg)
                self.assertNotIn("217", path.read_text())
                self.assertIn("216", path.read_text())
                j.snapshot(cfg)
                self.assertEqual(directory, j.STATE.resolve())
                state = j.json.loads((j.STATE/"state").read_text())
                state["active"] = True
                (j.STATE/"state").write_text(j.json.dumps(state))
                j.RESOLVED.touch()
                def timeout(*args, **kwargs):
                    if args[-1] == "mobile" and "up" in args:
                        self.assertFalse(j.RESOLVED.exists())
                        raise j.subprocess.TimeoutExpired(args, 75)
                    return command(*args, **kwargs)
                with patch.object(j, "run", side_effect=timeout):
                    with self.assertRaisesRegex(ValueError, "等待手機熱點"):
                        j.rollback(cfg)
                self.assertTrue(j.STATE.exists())
                self.assertEqual(path.read_text(), original)

    def auto_cfg(self, root, path):
        cfg = j.config(j.Path(j.__file__).with_name("jump-gateway.conf.example"))
        cfg.update(LAB_IF="lab", CORP_NETPLAN=str(path), CORP_ADDR="auto")
        return cfg

    def test_auto_config(self):
        with tempfile.TemporaryDirectory() as tmp:
            conf = j.Path(tmp) / "gw.conf"
            text = j.Path(j.__file__).with_name("jump-gateway.conf.example").read_text()
            text = j.re.sub(r"(?m)^CORP_ADDR=.*$", "CORP_ADDR=auto", text)
            conf.write_text(text)
            self.assertEqual(j.config(conf)["CORP_ADDR"], "auto")
            conf.write_text(text.replace("CORP_ADDR=auto", "CORP_ADDR=bogus"))
            with self.assertRaises(ValueError):
                j.config(conf)

    def test_auto_strip_keeps_policy(self):
        mark = dict(mark=1, table=216)
        eth = {"routes": [dict(to="default", table=216), dict(to="default", table=217)], "routing-policy": [mark]}
        doc = dict(network=dict(ethernets=dict(corp=eth)))
        j.strip_policy(doc, dict(CORP_ADDR="auto", CORP_SRC_RULE_PRIORITY="215", CORP_SRC_TABLE="217", CORP_IF="corp"))
        self.assertEqual(eth, {"routes": [dict(to="default", table=216)], "routing-policy": [mark]})

    def test_auto_policy_restore_accepts_dhcp_address(self):
        cfg = dict(self.cfg, CORP_NETPLAN="example.yaml", CORP_ADDR="auto", CORP_IF="eth0")
        with patch.object(j, "run", side_effect=["215: from 203.0.113.9 lookup 217", "default via 203.0.113.1 dev eth0 table 217 "]):
            j.policy(cfg, True)
        with patch.object(j, "run", side_effect=["215: from all lookup 217", "default via 203.0.113.1 dev eth0 table 217 "]):
            with self.assertRaises(ValueError):
                j.policy(cfg, True)

    def test_auto_suspends_and_resumes_source_dispatcher(self):
        with tempfile.TemporaryDirectory(dir=j.Path.cwd()) as tmp:
            root = j.Path(tmp)
            path = root / "company.yaml"
            src = root / "91-lab-corp-src"
            src.write_text("#!/bin/sh\n")
            src.chmod(0o755)
            cfg = self.auto_cfg(root, path)
            cfg["CORP_IF"] = "eth0"
            original = """network:
  ethernets:
    eth0:
      routes:
        - {to: default, table: 217}
        - {to: default, table: 216}
      routing-policy:
        - {mark: 1, table: 216}
"""
            path.write_text(original)
            rule = ["215: from 203.0.113.9 lookup 217"]
            calls = []
            def command(*args, **kwargs):
                calls.append(args)
                if args[:4] == ("ip", "-4", "rule", "del"):
                    rule.clear()
                    return ""
                if args[0] == str(src):
                    rule[:] = ["215: from 203.0.113.9 lookup 217"]
                    return ""
                if args[:2] == ("ip", "rule"):
                    return "\n".join(rule)
                if args[:2] == ("ip", "route"):
                    return "default via 203.0.113.1 dev eth0 table 217 " if "217" in path.read_text() else ""
                return ""
            with patch.multiple(j, RESOLVED=root/"resolved", STATE=root/"state", NETPLAN=root, SYSTEM=root, SYSCTL=root/"sysctl", UNIT=root/"unit", SRC_DISPATCH=src), patch.object(j, "run", side_effect=command):
                j.snapshot(cfg)
                j.netplan(cfg)
                self.assertFalse(src.exists())
                self.assertEqual(rule, [])
                j.netplan(cfg, True)
                self.assertTrue(src.exists())
                self.assertTrue(src.stat().st_mode & 0o100)
                self.assertIn((str(src), "eth0", "up"), calls)
                self.assertEqual(path.read_text(), original)

    def test_restore_readds_stripped_items_when_yaml_changed(self):
        with tempfile.TemporaryDirectory(dir=j.Path.cwd()) as tmp:
            root = j.Path(tmp)
            path = root / "company.yaml"
            cfg = j.config(j.Path(j.__file__).with_name("jump-gateway.conf.example"))
            cfg.update(LAB_IF="lab", CORP_NETPLAN=str(path), CORP_IF="eth0")
            path.write_text("""network:
  ethernets:
    eth0:
      routes:
        - {to: default, table: 217}
        - {to: default, table: 216}
      routing-policy:
        - {from: 198.51.100.3, table: 217, priority: 215}
        - {mark: 1, table: 216}
""")
            def command(*args, **kwargs):
                if args[:2] == ("ip", "rule"):
                    return "215: from 198.51.100.3 lookup 217" if "priority: 215" in path.read_text() else ""
                if args[:2] == ("ip", "route"):
                    return "default dev eth0 table 217" if "table: 217" in path.read_text() else ""
                return ""
            with patch.multiple(j, RESOLVED=root/"resolved", STATE=root/"state", NETPLAN=root, SYSTEM=root, SYSCTL=root/"sysctl", UNIT=root/"unit"), patch.object(j, "run", side_effect=command):
                j.snapshot(cfg)
                j.netplan(cfg)
                doc = j.yaml.safe_load(path.read_text())
                doc["network"]["ethernets"]["eth0"]["routes"].append({"to": "198.51.100.0/25", "via": "203.0.113.1"})
                path.write_text(j.yaml.safe_dump(doc, sort_keys=False))
                j.netplan(cfg, True)
                eth = j.yaml.safe_load(path.read_text())["network"]["ethernets"]["eth0"]
                self.assertIn({"to": "default", "table": 217}, eth["routes"])
                self.assertIn({"to": "198.51.100.0/25", "via": "203.0.113.1"}, eth["routes"])
                self.assertIn({"from": "198.51.100.3", "table": 217, "priority": 215}, eth["routing-policy"])

    def test_normalize(self):
        self.assertEqual(j.normalize("counter packets 3 bytes 40"), j.normalize("counter packets 8 bytes 20"))
        self.assertNotEqual(j.normalize("accept"), j.normalize("drop"))


if __name__ == "__main__":
    unittest.main()
