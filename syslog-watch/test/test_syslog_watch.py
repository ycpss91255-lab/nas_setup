import io
import json
import os
import socket
import tempfile
import threading
import unittest
from datetime import datetime
from pathlib import Path
from unittest.mock import patch

import syslog_watch as w


class WatchTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        self.addCleanup(patch.stopall)
        patch.multiple(w, LOG=root / "messages", STATE=root / "watch.json",
                       NODES=root / "nodes.yml").start()
        patch.dict(os.environ, SYSLOG_HOST="nas").start()
        os.environ.pop("SILENCE_MINUTES", None)
        self.connect = patch("socket.create_connection").start()
        self.udp = patch("socket.socket").start()
        self.send = self.udp.return_value.__enter__.return_value.sendto
        patch("socket.gethostname", return_value="nas").start()
        self.start = datetime(2026, 1, 2, 3, 4).timestamp()
        self.nodes("node-01")
        w.LOG.write_text("")
        self.watch = w.Watch(self.start)

    def nodes(self, *names):
        w.NODES.write_text("".join(
            f"- targets: ['{name}.lan:9100']\n  labels: {{host: {name}, gpu: jetson}}\n"
            for name in names))

    def log(self, host="node-01", stamp="2026-01-02T03:05:00", tail="app - - - ok\n"):
        with w.LOG.open("a") as out:
            out.write(f"<14>1 {stamp} {host} {tail}")

    def poll(self, seconds):
        self.watch.poll(self.start + seconds)

    def state(self):
        return json.loads(w.STATE.read_text())

    def message(self):
        return self.send.call_args.args[0].decode().split("syslog-watch: ")[1]

    def test_silence_restart_and_recovery(self):
        self.log()
        self.poll(0)
        self.connect.assert_called_once_with(("node-01.lan", 9100), timeout=2)
        self.poll(7199)
        self.send.assert_not_called()
        self.poll(7200)
        self.udp.assert_called_once_with(socket.AF_INET, socket.SOCK_DGRAM)
        self.send.assert_called_once_with(
            b"<27>Jan  2 05:04:00 nas syslog-watch: Syslog silent: node-01 is up but has sent no logs to the NAS since 2026-01-02 03:04.",
            ("nas", 514))
        self.connect.side_effect = socket.gaierror()
        self.poll(7260)
        self.connect.side_effect = None
        self.poll(7320)
        self.watch = w.Watch(self.start + 7380)
        self.poll(7380)
        self.log("node-010")
        self.log(tail="syslog-watch - - - Syslog silent: test\n")
        self.log(tail="syslog-watch: test\n")
        self.poll(7500)
        self.send.assert_called_once()
        self.log("NODE-01")
        self.poll(7560)
        self.assertEqual(self.message(), "Syslog resumed: node-01 is sending logs again at 2026-01-02 05:10 (silent since 2026-01-02 03:04).")
        self.log()
        self.poll(7620)
        self.assertEqual(self.send.call_count, 2)

    def test_restart_backlog_grace_and_normal_clock(self):
        self.nodes("a", "b")
        self.poll(0)
        self.log("a")
        self.log("b", "2030-01-01T00:00:00Z")
        self.watch = w.Watch(self.start + 8000)
        self.poll(8000)
        hosts = self.state()["hosts"]
        self.assertEqual(hosts["a"]["last"], self.start + 60)
        self.assertEqual(hosts["b"]["last"], self.start + 8000)
        self.log("b")
        self.poll(15199)
        self.send.assert_not_called()
        self.poll(15200)
        self.assertIn("a is up", self.message())
        self.assertEqual(self.state()["hosts"]["b"]["last"], self.start + 15199)

    def test_concurrent_probes_and_reconnect(self):
        self.nodes("a", "b")
        barrier = threading.Barrier(2, timeout=3)
        self.connect.side_effect = lambda *a, **kw: (barrier.wait(), self.connect.return_value)[1]
        self.poll(0)
        self.connect.side_effect = socket.gaierror()
        self.poll(7200)
        self.connect.side_effect = None
        self.poll(7260)
        self.poll(14459)
        self.send.assert_not_called()
        self.poll(14460)
        self.send.assert_called_once()
        self.connect.side_effect = TimeoutError()
        self.poll(14520)
        self.connect.side_effect = None
        self.poll(14580)
        self.poll(21780)
        self.send.assert_called_once()

    def test_reload_remove_and_batch(self):
        self.nodes("a", "b", "c")
        self.poll(0)
        with patch("sys.stderr", new_callable=io.StringIO) as err:
            w.NODES.unlink()
            self.poll(60)
            w.NODES.write_text("invalid")
            self.poll(7200)
            self.assertEqual(len(err.getvalue().splitlines()), 2)
        self.assertEqual(self.message(), "Syslog silent: 3 hosts are up but have sent no logs to the NAS for 120 min: a, b, c.")
        self.nodes("a", "b", "d")
        for name in "abc":
            self.log(name)
        self.poll(7260)
        self.assertEqual(self.message(), "Syslog resumed: 2 hosts are sending logs again: a, b.")
        self.assertEqual(set(self.state()["hosts"]), set("abd"))
        self.assertEqual(self.send.call_count, 2)

    def test_rename_by_replacing_the_file_sends_nothing(self):
        self.nodes("old", "b")
        self.poll(0)
        self.log("b")
        self.poll(7140)
        replacement = w.NODES.with_name("new.yml")
        replacement.write_text("- targets: ['new.lan:9100']\n  labels: {host: new}\n"
                               "- targets: ['b.lan:9100']\n  labels: {host: b}\n")
        os.replace(replacement, w.NODES)
        self.poll(7200)
        self.assertEqual(set(self.state()["hosts"]), {"new", "b"})
        self.log("new")
        self.log("b")
        self.poll(14000)
        self.send.assert_not_called()

    def test_limit(self):
        self.watch.minutes = 1
        self.nodes(*"abcdefg")
        self.poll(0)
        self.poll(60)
        self.assertTrue(self.message().endswith("for 1 min: a, b, c, d, e and 2 more."))
        for name in "abcdefg":
            self.log(name)
        self.poll(120)
        self.assertTrue(self.message().endswith("again: a, b, c, d, e and 2 more."))
        self.assertEqual(self.send.call_count, 2)

    def test_rotation_partial_and_truncation(self):
        self.nodes("a", "b", "c")
        self.poll(0)
        self.log("a", tail="unfinished")
        self.poll(60)
        self.assertEqual(self.state()["offset"], 0)
        with w.LOG.open("a") as out:
            out.write("\n")
        self.log("b", tail="unfinished")
        w.LOG.rename(w.LOG.with_name("messages_01"))
        self.log("c", tail="x" * 100 + "\n")
        self.poll(120)
        hosts = self.state()["hosts"]
        self.assertEqual([hosts[k]["last"] - self.start for k in "abc"], [120, 0, 120])
        w.LOG.write_text("")
        self.log("b")
        self.poll(180)
        self.assertEqual(self.state()["hosts"]["b"]["last"], self.start + 180)

    def test_atomic_retry(self):
        self.poll(0)
        original = w.STATE.read_bytes()
        for target in ("os.fsync", "pathlib.Path.replace"):
            with patch(target, side_effect=OSError()), self.assertRaises(OSError):
                self.poll(7200)
            self.send.assert_not_called()
            self.assertEqual(w.STATE.read_bytes(), original)
        self.send.side_effect = lambda *args: self.assertTrue(self.state()["hosts"]["node-01"]["since"])
        self.poll(7260)
        self.send.assert_called_once()

    def test_bad_state(self):
        for data in ("{", "{}", '{"inode":1,"offset":0,"hosts":{"a":null}}'):
            w.STATE.write_text(data)
            self.log()
            w.Watch(self.start).poll(self.start)
            self.assertEqual(w.STATE.with_name("watch.json.bad").read_text(), data)
            self.assertEqual(self.state()["offset"], w.LOG.stat().st_size)

    def test_targets_allow_trailing_comment(self):
        w.NODES.write_text("- targets: ['a.lan:9100'] # rack 1\n  labels: {host: a}\n")
        self.assertEqual(w.nodes(), {"a": ("a", "a.lan", 9100)})

    def test_host_after_other_labels(self):
        w.NODES.write_text("- targets: ['a.lan:9100']\n  labels: {gpu: jetson, host: A, rack: 1}\n")
        self.assertEqual(w.nodes(), {"a": ("A", "a.lan", 9100)})

    def test_check_lists_hosts_and_ignores_commented_targets(self):
        self.nodes("A", "b")
        with w.NODES.open("a") as out:
            out.write("  # - targets: ['old.lan:9100']\n")
        w.STATE.touch()
        with patch("sys.stdout", new_callable=io.StringIO) as stdout:
            w.check()
        self.assertEqual(stdout.getvalue(), "Parsed 2 hosts: A, b\n")

    def test_check_reports_missing_hosts(self):
        w.STATE.touch()
        for names in (("a",), ()):
            count = len(names)
            with self.subTest(count=count):
                self.nodes(*names)
                with w.NODES.open("a") as out:
                    out.write("- targets: ['bad.lan:9100']\n  labels: {gpu: jetson}\n")
                with patch("sys.stdout", new_callable=io.StringIO) as stdout:
                    with self.assertRaisesRegex(ValueError, f"{count} hosts for {count + 1} targets"):
                        w.check()
                self.assertEqual(stdout.getvalue(), f"Parsed {count} hosts: {', '.join(names)}\n")

    def test_check_and_heartbeat(self):
        self.poll(0)
        os.utime(w.STATE, (0, 0))
        with self.assertRaises(ValueError):
            w.check()
        self.poll(60)
        w.check()
        w.NODES.unlink()
        with self.assertRaises(OSError):
            w.check()
        self.nodes("a")
        w.LOG.unlink()
        with self.assertRaises(OSError):
            w.check()

    def test_check_requires_a_reachable_node(self):
        self.poll(0)
        self.connect.side_effect = OSError
        with self.assertRaises(ValueError):
            w.check()

    def test_interval(self):
        with patch("time.sleep", side_effect=KeyboardInterrupt) as sleep, self.assertRaises(KeyboardInterrupt):
            w.main()
        sleep.assert_called_once_with(60)

    def test_offline_recovery_survives_restart(self):
        w.NODES.write_text("- targets: ['192.0.2.21:9100']\n  labels: {host: node-01}\n")
        self.poll(0)
        self.connect.assert_called_once_with(("192.0.2.21", 9100), timeout=2)
        self.poll(7200)
        self.log()
        self.connect.side_effect = TimeoutError()
        self.poll(7260)
        self.send.assert_called_once()
        self.watch = w.Watch(self.start + 7320)
        self.connect.side_effect = None
        self.poll(7320)
        self.assertIn("again at 2026-01-02 05:05", self.message())
        self.assertEqual(self.send.call_count, 2)

    def test_failed_recovery_write_replays_log(self):
        self.poll(0)
        self.poll(7200)
        self.log()
        with patch("os.fsync", side_effect=OSError()), self.assertRaises(OSError):
            self.poll(7260)
        self.send.assert_called_once()
        self.assertEqual(self.state()["offset"], 0)
        self.poll(7320)
        self.assertIn("Syslog resumed:", self.message())
        self.assertEqual(self.send.call_count, 2)

    def test_inconsistent_recovery_state_is_quarantined(self):
        self.poll(0)
        state = self.state()
        state["hosts"]["node-01"]["resumed"] = self.start
        w.STATE.write_text(json.dumps(state))
        w.Watch(self.start).poll(self.start)
        self.assertTrue(w.STATE.with_name("watch.json.bad").exists())
        self.send.assert_not_called()

    def test_check_five_minute_boundary(self):
        self.poll(0)
        updated = w.STATE.stat().st_mtime
        with patch("time.time", return_value=updated + 300):
            w.check()
        with patch("time.time", return_value=updated + 301), self.assertRaises(ValueError):
            w.check()
