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
                self.assertEqual(j.UPLINK.read_text(), original.replace("wlan0", "lab"))
                raise RuntimeError
            return ""
        with patch.object(j, "run", side_effect=command), patch.object(j, "default"), patch.object(j, "profiles"):
            with self.assertRaises(RuntimeError):
                j.apply(dict(self.cfg, SETTLE_SEC="0"))
            self.assertEqual(j.UPLINK.read_text(), original)
            self.assertFalse(j.dropin(self.cfg).exists())
            self.assertIn(("systemctl", "disable", "--now", "corp-routes.timer"), calls)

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
            j.strict_off()
            self.assertFalse(j.DISPATCH.exists())

    def test_shared(self):
        cfg = self.cfg
        raw = j.run("nmcli", "--offline", "con", "add", "type", "ethernet", "ifname", "lab",
                    "ipv4.method", "shared", "ipv4.addresses", "192.0.2.1/24", *j.options(j.target(cfg)))
        self.assertIn(cfg["GW"], raw)
        self.assertIn("route-metric=40", raw)
        self.assertIsNone(j.run("nmcli", "--offline", "con", "modify", "ipv4.dns", cfg["JUMP_DNS"],
                                data=raw, optional=True))

    def test_metric_and_link(self):
        with patch.object(j, "run", return_value="default via 192.0.2.4 dev lab metric 400"):
            with self.assertRaises(ValueError):
                j.default(self.cfg)
            with self.assertRaises(ValueError):
                j.names(self.cfg)

    def test_hashes(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(j, "NETPLAN", j.Path(tmp)), patch.object(j, "run", return_value=""), patch.object(j, "settings", side_effect=lambda con, key: con):
            for name in ("lab", "mobile", "other"):
                (j.NETPLAN / f"90-NM-{name}.yaml").touch()
            keys = j.protected(self.cfg)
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

    def test_normalize(self):
        self.assertEqual(j.normalize("counter packets 3 bytes 40"), j.normalize("counter packets 8 bytes 20"))
        self.assertNotEqual(j.normalize("accept"), j.normalize("drop"))


if __name__ == "__main__":
    unittest.main()
