import tempfile
import unittest
from unittest.mock import patch
import jump_gateway as j


class Jump(unittest.TestCase):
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
                    return "215: from all lookup 217" if path.read_text() == original else ""
                if args[:2] == ("ip", "route"):
                    return "default table 217" if path.read_text() == original else ""
                if args[0] == "nft":
                    self.assertEqual(args[1], "list")
                if args[0] == "sshd":
                    self.assertEqual(args[1:], ("-T",))
                return ""
            with patch.multiple(j, STATE=root/"state", NETPLAN=root, SYSTEM=root, SYSCTL=root/"sysctl", UNIT=root/"unit"), patch.object(j, "run", side_effect=command):
                j.snapshot(cfg)
                directory = j.STATE.resolve()
                j.netplan(cfg)
                self.assertNotIn("217", path.read_text())
                self.assertIn("216", path.read_text())
                j.snapshot(cfg)
                self.assertEqual(directory, j.STATE.resolve())
                j.rollback(cfg)
                self.assertEqual(path.read_text(), original)

    def test_normalize(self):
        self.assertEqual(j.normalize("counter packets 3 bytes 40"), j.normalize("counter packets 8 bytes 20"))
        self.assertNotEqual(j.normalize("accept"), j.normalize("drop"))


if __name__ == "__main__":
    unittest.main()
