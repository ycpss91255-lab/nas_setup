import io
import json
import os
import re
import socket
import smtplib
import tempfile
import unittest
from datetime import datetime
from pathlib import Path
from unittest.mock import Mock, call, patch
from uuid import uuid4



def entry(consumer, key, mail=None, uid="student", gecos=None):
    attrs = {"uid": [uid.encode()]}
    if mail is not None:
        attrs["mail"] = [mail.encode()]
    if gecos is not None:
        attrs["gecos"] = [gecos.encode()]
    consumer.syncrepl_entry(f"uid={uid},ou=people", attrs, key)


class WelcomeTest(unittest.TestCase):
    def setUp(self):
        import welcome

        self.app = welcome
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.directory = Path(tmp.name)
        self.state = self.directory / "notified.json"
        self.key = str(uuid4())
        self.address = f"student-{uuid4().hex[:8]}@example.com"
        self.send = Mock()
        self.error = Mock()
        self.elapsed = 0
        clock = patch.object(self.app.time, "monotonic", side_effect=lambda: self.elapsed)
        clock.start()
        self.addCleanup(clock.stop)

    def advance(self, seconds):
        self.elapsed += seconds

    def keys(self):
        data = json.loads(self.state.read_text())
        self.assertIsInstance(data, dict)
        return set(data)

    def consume(self, listen):
        return self.app.run(state_dir=self.directory, listen=listen, send=self.send,
                           report_err=self.error, sleep=Mock(side_effect=self.advance), outage_limit=3)

    def outage(self, steps, start=datetime(2026, 1, 2, 3, 0).timestamp()):
        from ldap import SERVER_DOWN

        elapsed = [0]

        def listen(sync):
            if steps and steps[0](elapsed[0]):
                steps.pop(0)
                sync.syncrepl_refreshdone()
                if not steps:
                    return
                elapsed[0] += 1000
            if elapsed[0] > 7200:
                raise AssertionError("never recovered")
            raise SERVER_DOWN()

        def sleep(seconds):
            elapsed[0] += seconds

        with patch.object(self.app.time, "monotonic", side_effect=lambda: elapsed[0]), \
                patch.object(self.app.time, "time", side_effect=lambda: start + elapsed[0]):
            return self.app.run(state_dir=self.directory, listen=listen, send=self.send,
                                report_err=self.error, sleep=sleep)

    def test_short_outage_at_startup_sends_nothing(self):
        self.state.write_text("{}")
        self.assertEqual(self.outage([lambda now: now >= 10]), 0)
        self.error.assert_not_called()
        self.assertFalse((self.directory / "fault").exists())

    def test_short_outage_after_long_connection_sends_nothing(self):
        self.state.write_text("{}")
        self.assertEqual(self.outage([lambda now: True, lambda now: now >= 1010]), 0)
        self.error.assert_not_called()

    def test_long_outage_reports_once_across_restarts_and_recovers_once(self):
        self.state.write_text("{}")
        down = [lambda now: False]
        self.assertEqual(self.outage(down), 1)
        self.assertEqual(self.outage(down), 1)
        self.error.assert_called_once_with("Welcome mail service cannot reach the LDAP server.")
        restarted = datetime(2026, 1, 2, 3, 30).timestamp()
        self.assertEqual(self.outage([lambda now: True], start=restarted), 0)
        self.assertEqual(self.error.call_args_list[1:], [call(
            "Welcome mail service recovered at 2026-01-02 03:30 (failing since 2026-01-02 03:00)."
        )])

    def test_outage_is_reported_only_after_three_minutes(self):
        self.state.write_text("{}")
        self.assertEqual(self.outage([lambda now: now >= 170]), 0)
        self.error.assert_not_called()

    def test_outage_is_reported_at_the_three_minute_mark(self):
        self.state.write_text("{}")
        self.assertEqual(self.outage([lambda now: now >= 180.5]), 1)
        self.error.assert_called_once_with("Welcome mail service cannot reach the LDAP server.")

    def test_baseline_marks_all_existing_accounts_at_refresh_done(self):
        other = str(uuid4())
        empty = str(uuid4())

        def initial(sync):
            entry(sync, self.key, self.address)
            entry(sync, empty, "")
            entry(sync, other, uid="other")
            self.assertFalse(self.state.exists())
            sync.syncrepl_refreshdone()
            self.assertEqual(self.keys(), {self.key, empty, other})
            entry(sync, other, self.address, uid="other")
            entry(sync, empty, self.address)
            self.send.assert_not_called()
            self.assertEqual(self.keys(), {self.key, empty, other})

        self.assertEqual(self.consume(initial), 0)
        self.error.assert_not_called()

    def test_consumer_requires_recovery_reporter(self):
        with self.assertRaises(TypeError):
            self.app.Consumer(self.directory, self.send, self.error)

    def test_corrupt_fault_recovers_using_mtime(self):
        fault = self.directory / "fault"
        fault.write_bytes(b"\xff")
        started = datetime(2026, 1, 2, 3, 4).timestamp()
        os.utime(fault, (started, started))
        self.assertEqual(self.app.read_fault(fault), (None, fault.stat().st_mtime_ns))
        with patch.object(self.app.time, "time", return_value=datetime(2026, 1, 2, 3, 15).timestamp()):
            self.assertEqual(self.consume(lambda sync: sync.syncrepl_refreshdone()), 0)
        self.assertEqual(self.error.call_args_list, [call(
            "Welcome mail service recovered at 2026-01-02 03:15 (failing since 2026-01-02 03:04)."
        )])
        self.assertFalse(fault.exists())

    def test_mail_fault_survives_repeated_failures_during_resync(self):
        self.state.write_text("{}")
        self.send.side_effect = smtplib.SMTPException()

        def listen(sync):
            entry(sync, self.key, self.address)
            sync.syncrepl_refreshdone()

        for _ in range(3):
            self.assertEqual(self.consume(listen), 0)
        self.error.assert_called_once()
        self.assertEqual((self.directory / "fault-mail").read_text(), "mail")
        self.assertFalse((self.directory / "fault").exists())

    def test_mail_recovery_after_disconnect_before_refresh_done(self):
        from ldap import SERVER_DOWN

        self.state.write_text("{}")
        fault = self.directory / "fault-mail"
        self.send.side_effect = [smtplib.SMTPException(), None]

        def listen(sync):
            entry(sync, self.key, self.address)
            self.assertEqual(fault.read_text(), "mail")
            self.error.assert_called_once_with("Welcome mail delivery failed.")
            if attempts.call_count < 3:
                raise SERVER_DOWN()
            sync.syncrepl_refreshdone()

        attempts = Mock(side_effect=listen)
        self.assertEqual(self.consume(attempts), 0)
        self.assertEqual(self.send.call_count, 2)
        self.assertEqual(self.keys(), {self.key})
        self.assertEqual(self.error.call_count, 2)
        self.assertRegex(self.error.call_args.args[0], "^Welcome mail delivery recovered at ")
        self.assertFalse(fault.exists())

    def test_mail_recovery_after_restart_with_retry_already_recorded(self):
        self.state.write_text("{}")
        fault = self.directory / "fault-mail"
        fault.write_text("mail")

        def replay(sync):
            entry(sync, self.key, self.address)
            self.error.assert_not_called()
            self.assertTrue(fault.exists())

        self.assertEqual(self.consume(replay), 0)
        self.assertEqual(self.keys(), {self.key})

        def restart(sync):
            replay(sync)
            sync.syncrepl_refreshdone()

        self.assertEqual(self.consume(restart), 0)
        self.send.assert_called_once()
        self.error.assert_called_once()
        self.assertRegex(self.error.call_args.args[0], "^Welcome mail delivery recovered at ")
        self.assertFalse(fault.exists())

    def test_mail_recovery_when_last_failed_address_is_removed(self):
        self.state.write_text("{}")
        fault = self.directory / "fault-mail"
        other = str(uuid4())
        self.send.side_effect = smtplib.SMTPException()

        def listen(sync):
            entry(sync, self.key, self.address)
            entry(sync, other, self.address)
            entry(sync, self.key)
            sync.syncrepl_refreshdone()
            self.assertEqual(fault.read_text(), "mail")
            self.error.assert_called_once_with("Welcome mail delivery failed.")
            entry(sync, other, "")

        self.assertEqual(self.consume(listen), 0)
        self.assertEqual(self.send.call_count, 2)
        self.assertEqual(self.keys(), set())
        self.assertEqual(self.error.call_count, 2)
        self.assertRegex(self.error.call_args.args[0], "^Welcome mail delivery recovered at ")
        self.assertFalse(fault.exists())

    def test_mail_recovery_when_failed_accounts_are_deleted(self):
        self.state.write_text("{}")
        fault = self.directory / "fault-mail"
        other = str(uuid4())
        self.send.side_effect = smtplib.SMTPException()

        def listen(sync):
            sync.syncrepl_refreshdone()
            entry(sync, self.key, self.address)
            entry(sync, other, self.address)
            sync.syncrepl_delete([str(uuid4())])
            self.assertEqual(fault.read_text(), "mail")
            self.error.assert_called_once_with("Welcome mail delivery failed.")
            sync.syncrepl_delete([self.key, other])

        self.assertEqual(self.consume(listen), 0)
        self.assertEqual(self.error.call_count, 2)
        self.assertRegex(self.error.call_args.args[0], "^Welcome mail delivery recovered at ")
        self.assertFalse(fault.exists())

    def test_mail_recovery_after_empty_resync(self):
        self.state.write_text("{}")
        fault = self.directory / "fault-mail"
        fault.write_text("mail")
        for _ in range(2):
            self.assertEqual(self.consume(lambda sync: sync.syncrepl_refreshdone()), 0)
        self.send.assert_not_called()
        self.error.assert_called_once()
        self.assertRegex(self.error.call_args.args[0], "^Welcome mail delivery recovered at ")
        self.assertFalse(fault.exists())

    def test_login_refusal_keeps_mail_pending_after_another_delivery(self):
        self.state.write_text("{}")
        fault = self.directory / "fault-mail"
        fault.write_text("mail")
        self.send.side_effect = [None, self.app.ShareLoginError()]
        other = str(uuid4())

        def listen(sync):
            entry(sync, other, self.address)
            entry(sync, self.key, self.address)
            entry(sync, str(uuid4()), self.address)
            sync.syncrepl_refreshdone()
            self.assertEqual(fault.read_text(), "mail")
            entry(sync, self.key)

        self.assertEqual(self.consume(listen), 0)
        self.assertEqual(self.send.call_count, 2)
        self.assertEqual(self.keys(), {other})
        self.assertEqual(fault.read_text(), "mail")
        self.error.assert_called_once_with("Welcome mail service cannot log in to the NAS, new accounts are waiting.")

    def test_pending_login_probe_prevents_mail_recovery(self):
        self.state.write_text("{}")
        fault = self.directory / "fault-mail"
        fault.write_text("mail")
        (self.directory / "fault-login").write_text("1")

        def listen(sync):
            entry(sync, self.key, self.address)
            sync.syncrepl_refreshdone()
            self.error.assert_not_called()
            self.assertEqual(fault.read_text(), "mail")
            entry(sync, self.key)

        with patch.dict(os.environ, {"SHARE_USER": uuid4().hex}), \
                patch.object(self.app, "share_login", side_effect=OSError()):
            self.assertEqual(self.consume(listen), 0)
        self.send.assert_not_called()
        self.error.assert_called_once()
        self.assertRegex(self.error.call_args.args[0], "^Welcome mail delivery recovered at ")
        self.assertFalse(fault.exists())

    def test_mail_recovery_uses_mtime_and_retries_before_removing_fault(self):
        self.state.write_text("{}")
        fault = self.directory / "fault-mail"
        fault.write_text("mail")
        started = datetime(2026, 1, 2, 3, 4).timestamp()
        os.utime(fault, (started, started))

        def report(message):
            self.assertEqual(fault.read_text(), "mail")
            if self.error.call_count == 1:
                raise OSError()

        def listen(sync):
            entry(sync, self.key, self.address)
            self.assertEqual(fault.exists(), pending_before)
            sync.syncrepl_refreshdone()

        self.error.side_effect = report
        with patch.object(self.app.time, "time") as now:
            for minute, pending in ((15, True), (20, False), (25, False)):
                pending_before = fault.exists()
                now.return_value = datetime(2026, 1, 2, 3, minute).timestamp()
                self.assertEqual(self.consume(listen), 0)
                self.assertEqual(fault.exists(), pending)
        self.assertEqual(self.error.call_args_list, [
            call("Welcome mail delivery recovered at 2026-01-02 03:15 (failing since 2026-01-02 03:04)."),
            call("Welcome mail delivery recovered at 2026-01-02 03:20 (failing since 2026-01-02 03:04)."),
        ])

    def test_service_recovery_preserves_start_across_repeats_and_kind_changes(self):
        from ldap import SERVER_DOWN

        fault = self.directory / "fault"
        fault.write_text("ldap")
        started = datetime(2026, 1, 2, 3, 4).timestamp()
        os.utime(fault, (started, started))
        self.assertEqual(self.consume(Mock(side_effect=SERVER_DOWN())), 1)
        self.error.assert_not_called()
        self.assertEqual(self.consume(Mock(side_effect=OSError())), 1)
        self.assertEqual(fault.read_text(), "state")
        self.assertEqual(fault.stat().st_mtime, started)
        with patch.object(self.app.time, "time", return_value=datetime(2026, 1, 2, 3, 15).timestamp()):
            for _ in range(2):
                self.assertEqual(self.consume(lambda sync: sync.syncrepl_refreshdone()), 0)
        self.assertEqual(self.error.call_args_list, [call(self.app.STATE_ERROR), call(
            "Welcome mail service recovered at 2026-01-02 03:15 (failing since 2026-01-02 03:04)."
        )])

    def test_fault_retry_preserves_start_for_recovery_after_restart(self):
        self.directory.rmdir()
        fault = self.directory / "fault"
        started = datetime(2026, 1, 2, 3, 4).timestamp()

        def sleep(seconds):
            self.assertEqual(seconds, 3600)
            now.return_value += seconds
            self.directory.mkdir()

        with patch.object(self.app.time, "time", return_value=started) as now:
            self.assertEqual(self.app.run(state_dir=self.directory, listen=Mock(side_effect=OSError()),
                                          send=self.send, report_err=self.error, sleep=sleep), 1)
            self.assertEqual(fault.read_text(), "state")
            self.assertEqual(fault.stat().st_mtime, started)
            self.assertNotIn(fault, self.app._unwritten_faults)
            self.assertEqual(self.consume(lambda sync: sync.syncrepl_refreshdone()), 0)
        self.assertEqual(self.error.call_args_list, [call(self.app.STATE_ERROR), call(
            "Welcome mail service recovered at 2026-01-02 04:04 (failing since 2026-01-02 03:04)."
        )])

    def test_failed_fault_write_preserves_original_and_removes_temp_file(self):
        fault = self.directory / "fault"
        fault.write_text("ldap")
        os.utime(fault, (1, 1))
        started = fault.stat().st_mtime_ns

        def truncate_then_fail(path, kind):
            with path.open("w"):
                raise OSError("disk full")

        with patch.object(Path, "write_text", autospec=True, side_effect=truncate_then_fail) as write:
            self.assertEqual(self.consume(Mock(side_effect=OSError())), 1)
        self.assertEqual(fault.read_text(), "ldap")
        self.assertEqual(fault.stat().st_mtime_ns, started)
        self.assertEqual(list(self.directory.iterdir()), [fault])
        self.assertEqual(write.call_count, 2)

    def test_unwritten_fault_recovery_keeps_first_time_until_report_succeeds(self):
        with patch.object(Path, "write_text", side_effect=OSError()), patch.object(self.app.time, "time") as now:
            for minute, error in ((4, RuntimeError()), (6, RuntimeError()), (8, OSError())):
                now.return_value = datetime(2026, 1, 2, 3, minute).timestamp()
                self.assertEqual(self.consume(Mock(side_effect=error)), 1)
        self.error.side_effect = [OSError(), None]
        with patch.object(self.app.time, "time") as now:
            for minute in (15, 20, 25):
                now.return_value = datetime(2026, 1, 2, 3, minute).timestamp()
                self.assertEqual(self.consume(lambda sync: sync.syncrepl_refreshdone()), 0)
        self.assertEqual(self.error.call_args_list, [
            call("Welcome mail service stopped unexpectedly."),
            call(self.app.STATE_ERROR),
            call("Welcome mail service recovered at 2026-01-02 03:15 (failing since 2026-01-02 03:04)."),
            call("Welcome mail service recovered at 2026-01-02 03:20 (failing since 2026-01-02 03:04)."),
        ])

    def test_mixed_deliveries_keep_fault_across_reconnect(self):
        from ldap import SERVER_DOWN

        self.state.write_text("{}")
        fault = self.directory / "fault-mail"
        self.send.side_effect = [smtplib.SMTPException(), None, None, smtplib.SMTPException(), None]
        failed = call("Welcome mail delivery failed.")

        def listen(sync):
            if attempts.call_count == 1:
                entry(sync, self.key, self.address)
                entry(sync, str(uuid4()), "other@example.org", uid="other")
                sync.syncrepl_refreshdone()
                self.assertEqual(self.error.call_args_list, [failed])
                self.assertEqual(fault.read_text(), "mail")
                raise SERVER_DOWN()
            entry(sync, str(uuid4()), "third@example.org", uid="third")
            entry(sync, self.key, self.address)
            sync.syncrepl_refreshdone()
            self.assertEqual(self.error.call_args_list, [failed])
            self.assertEqual(fault.read_text(), "mail")
            now.return_value += 300
            entry(sync, self.key, self.address)

        attempts = Mock(side_effect=listen)
        with patch.object(self.app.time, "time", return_value=datetime(2026, 1, 2, 3, 4).timestamp()) as now:
            self.assertEqual(self.consume(attempts), 0)
        self.assertEqual(self.error.call_args_list, [failed, call(
            "Welcome mail delivery recovered at 2026-01-02 03:09 (failing since 2026-01-02 03:04)."
        )])
        self.assertFalse(fault.exists())

    def test_manual_resend_reports_recovery_only_at_next_clean_refresh(self):
        self.state.write_text("{}")
        fault = self.directory / "fault-mail"
        self.send.side_effect = [smtplib.SMTPException(), None, None]
        other = str(uuid4())
        uid = uuid4().hex

        def listen(sync):
            sync.syncrepl_refreshdone()
            entry(sync, self.key, self.address)
            self.assertEqual(fault.read_text(), "mail")
            lookup = Mock(return_value=(self.key, self.address, uid, uid))
            self.assertEqual(self.app.manual_send([uid], state_dir=self.directory, lookup=lookup,
                                                  send=self.send, out=io.StringIO()), 0)
            self.assertEqual(fault.read_text(), "mail")
            entry(sync, other, self.address)
            self.assertEqual(self.keys(), {self.key, other})
            self.assertEqual(fault.read_text(), "mail")

        def replay(sync):
            entry(sync, self.key, self.address)
            entry(sync, other, self.address)
            self.error.assert_called_once_with("Welcome mail delivery failed.")
            sync.syncrepl_refreshdone()

        with patch.object(self.app.time, "time", return_value=datetime(2026, 1, 2, 3, 4).timestamp()) as now:
            self.assertEqual(self.consume(listen), 0)
            now.return_value += 300
            self.assertEqual(self.consume(replay), 0)
        self.assertEqual(self.send.call_count, 3)
        self.assertEqual(self.error.call_args_list, [
            call("Welcome mail delivery failed."),
            call("Welcome mail delivery recovered at 2026-01-02 03:09 (failing since 2026-01-02 03:04)."),
        ])
        self.assertFalse(fault.exists())

    def test_manual_resend_before_refresh_recovers_in_same_connection(self):
        self.state.write_text("{}")
        uid = uuid4().hex
        self.send.side_effect = [smtplib.SMTPException(), None]

        def listen(sync):
            entry(sync, self.key, self.address)
            lookup = Mock(return_value=(self.key, self.address, uid, uid))
            self.assertEqual(self.app.manual_send([uid], state_dir=self.directory, lookup=lookup,
                                                  send=self.send, out=io.StringIO()), 0)
            self.assertTrue((self.directory / "fault-mail").exists())
            sync.syncrepl_refreshdone()
            self.assertFalse((self.directory / "fault-mail").exists())

        self.assertEqual(self.consume(listen), 0)
        self.assertEqual(len(self.error.call_args_list), 2)

    def test_fail_succeed_fail_reports_recovery_between_failures(self):
        self.state.write_text("{}")
        self.send.side_effect = [smtplib.SMTPException(), None, smtplib.SMTPException()]

        def listen(sync):
            sync.syncrepl_refreshdone()
            entry(sync, self.key, self.address)
            now.return_value += 300
            entry(sync, self.key, self.address)
            self.assertFalse((self.directory / "fault-mail").exists())
            entry(sync, str(uuid4()), self.address)

        with patch.object(self.app.time, "time", return_value=datetime(2026, 1, 2, 3, 4).timestamp()) as now:
            self.assertEqual(self.consume(listen), 0)
        self.assertEqual(self.error.call_args_list, [
            call("Welcome mail delivery failed."),
            call("Welcome mail delivery recovered at 2026-01-02 03:09 (failing since 2026-01-02 03:04)."),
            call("Welcome mail delivery failed."),
        ])

    def test_mail_fault_survives_other_fault_recovery(self):
        from ldap import SERVER_DOWN

        self.state.write_text("{}")
        self.send.side_effect = smtplib.SMTPException()

        def failing_mail(sync):
            entry(sync, self.key, self.address)
            sync.syncrepl_refreshdone()

        self.assertEqual(self.consume(failing_mail), 0)
        self.assertEqual(self.consume(Mock(side_effect=SERVER_DOWN())), 1)
        self.assertEqual(self.error.call_count, 2)
        self.assertEqual(self.consume(failing_mail), 0)
        self.assertFalse((self.directory / "fault").exists())
        self.assertEqual((self.directory / "fault-mail").read_text(), "mail")
        self.assertEqual(self.consume(failing_mail), 0)
        self.assertEqual(self.error.call_count, 3)

    def test_delivery_success_keeps_other_fault(self):
        from ldap import SERVER_DOWN

        self.state.write_text("{}")
        down = Mock(side_effect=SERVER_DOWN())
        self.assertEqual(self.consume(down), 1)
        self.error.assert_called_once()

        def deliver_then_drop(sync):
            entry(sync, self.key, self.address)
            raise SERVER_DOWN()

        self.assertEqual(self.consume(deliver_then_drop), 1)
        self.send.assert_called_once()
        self.assertEqual((self.directory / "fault").read_text(), "ldap")
        self.error.assert_called_once()

    def test_other_error_during_mail_fault_is_reported(self):
        self.state.write_text("{}")
        self.send.side_effect = smtplib.SMTPException()

        def listen(sync):
            sync.syncrepl_refreshdone()
            entry(sync, self.key, self.address)
            raise RuntimeError()

        self.assertNotEqual(self.consume(listen), 0)
        self.assertEqual(self.error.call_count, 2)

    def test_unwritable_fault_backs_off_and_remembers_kind(self):
        crash = Mock(side_effect=RuntimeError())
        with patch.object(Path, "write_text", side_effect=OSError()):
            for _ in range(2):
                sleep = Mock(side_effect=[None, AssertionError("repeated backoff")])
                self.assertEqual(self.app.run(state_dir=self.directory, listen=crash,
                                              send=self.send, report_err=self.error,
                                              sleep=sleep, outage_limit=3), 1)
                self.error.assert_called_once()
                if crash.call_count == 1:
                    sleep.assert_called_once_with(3600)
        self.assertEqual(crash.call_count, 2)

    def test_read_only_state_dir_reports_once_and_backs_off(self):
        self.state.write_text("{}")
        self.directory.chmod(0o555)
        self.addCleanup(self.directory.chmod, 0o755)
        if os.geteuid() == 0:
            os.seteuid(65534)
            self.addCleanup(os.seteuid, 0)
        sleeps = []
        for _ in range(2):
            sleep = Mock(side_effect=self.advance)
            self.assertEqual(self.app.run(state_dir=self.directory,
                                          listen=lambda sync: sync.syncrepl_refreshdone(),
                                          send=self.send, report_err=self.error,
                                          sleep=sleep, outage_limit=3), 1)
            self.error.assert_called_once_with(self.app.STATE_ERROR)
            sleeps.append(sleep.call_args_list)
        self.assertEqual(sleeps, [[call(3600)], []])
        self.app._unwritten_faults.clear()
        sleep = Mock(side_effect=self.advance)
        self.assertEqual(self.app.run(state_dir=self.directory,
                                      listen=lambda sync: sync.syncrepl_refreshdone(),
                                      send=self.send, report_err=self.error,
                                      sleep=sleep, outage_limit=3), 1)
        self.assertEqual(self.error.call_count, 2)
        sleep.assert_called_once_with(3600)
        self.assertEqual(self.state.read_text(), "{}")
        self.assertFalse((self.directory / "fault").exists())

    def test_read_only_state_dir_does_not_resend_pending_account(self):
        for existing_fault in (None, "state"):
            with self.subTest(existing_fault=existing_fault):
                self.directory.chmod(0o755)
                self.state.write_text("{}")
                fault = self.directory / "fault"
                fault.unlink(missing_ok=True)
                if existing_fault:
                    fault.write_text(existing_fault)
                send = Mock()
                self.directory.chmod(0o555)
                self.addCleanup(self.directory.chmod, 0o755)
                if os.geteuid() == 0:
                    os.seteuid(65534)

                def listen(sync):
                    entry(sync, self.key, self.address)
                    sync.syncrepl_refreshdone()

                try:
                    for _ in range(3):
                        self.app._unwritten_faults.clear()
                        self.assertEqual(self.app.run(state_dir=self.directory, listen=listen,
                                                      send=send, report_err=self.error,
                                                      sleep=Mock(side_effect=self.advance), outage_limit=3), 1)
                finally:
                    if os.getuid() == 0:
                        os.seteuid(0)
                    self.app._unwritten_faults.clear()
                self.assertLessEqual(send.call_count, 1)
                self.assertEqual(self.state.read_text(), "{}")

    def test_corrupt_state_at_refresh_done(self):
        self.state.write_text("{}")
        fault = self.directory / "fault"
        fault.write_text("ldap")

        def listen(sync):
            self.state.write_bytes(b"{")
            sync.syncrepl_refreshdone()

        self.error.side_effect = lambda message: self.assertEqual(fault.read_text(), "ldap")
        self.assertEqual(self.consume(listen), 1)
        self.assertEqual(self.state.read_bytes(), b"{")
        self.error.assert_called_once_with(self.app.STATE_ERROR)
        self.assertTrue(fault.exists())

    def test_refresh_save_failure_preserves_fault(self):
        self.state.write_text("{}")
        fault = self.directory / "fault"
        fault.write_text("ldap")
        sync = self.app.Consumer(self.directory, self.send, self.error, report_recovery=Mock())
        with patch.object(sync, "save", side_effect=OSError()):
            with self.assertRaises(OSError):
                sync.syncrepl_refreshdone()
        self.assertEqual(fault.read_text(), "ldap")

    def test_state_corrupted_while_running_stops_without_sending(self):
        self.state.write_text("{}")

        def listen(sync):
            sync.syncrepl_refreshdone()
            entry(sync, str(uuid4()))
            self.state.write_text("{")
            entry(sync, self.key, self.address)

        self.assertNotEqual(self.consume(listen), 0)
        self.send.assert_not_called()
        self.assertEqual(self.state.read_text(), "{")
        self.error.assert_called_once_with(self.app.STATE_ERROR)

    def test_empty_baseline_then_mail_added(self):
        def listen(sync):
            sync.syncrepl_refreshdone()
            self.assertEqual(self.keys(), set())
            entry(sync, self.key)
            entry(sync, self.key, "")
            self.send.assert_not_called()
            self.assertEqual(self.keys(), set())
            entry(sync, self.key, self.address)
            self.send.assert_called_once_with(self.address, "student", "student")
            self.assertEqual(self.keys(), {self.key})

        self.assertEqual(self.consume(listen), 0)

    def test_refresh_replay_and_uid_reuse(self):
        self.state.write_text("{}")
        new = str(uuid4())

        def listen(sync):
            entry(sync, self.key, self.address, gecos="小明")
            sync.syncrepl_refreshdone()
            entry(sync, self.key, self.address, uid="renamed")

        self.assertEqual(self.consume(listen), 0)
        self.assertEqual(self.consume(listen), 0)
        self.send.assert_called_once_with(self.address, "student", "小明")
        self.assertEqual(self.consume(lambda sync: entry(sync, new, self.address)), 0)
        self.assertEqual(self.send.call_count, 2)
        self.assertEqual(self.keys(), {self.key, new})

    def test_atomic_replace_after_delivery(self):
        self.state.write_text("{}")
        original = self.state.stat().st_ino

        def deliver(*args):
            self.assertEqual(self.keys(), set())

        self.send.side_effect = deliver
        with self.state.open() as previous:
            self.assertEqual(self.consume(lambda sync: entry(sync, self.key, self.address)), 0)
            self.send.assert_called_once()
            self.assertEqual(json.load(previous), {})
            self.assertNotEqual(self.state.stat().st_ino, original)
        self.assertEqual(self.keys(), {self.key})

    def test_failed_delivery_can_retry(self):
        self.state.write_text("{}")
        self.send.side_effect = smtplib.SMTPException()

        def listen(sync):
            sync.syncrepl_refreshdone()
            entry(sync, self.key, self.address)

        self.consume(listen)
        self.send.assert_called_once()
        self.assertEqual(self.keys(), set())
        self.send.side_effect = None
        self.assertEqual(self.consume(listen), 0)
        self.assertEqual(self.send.call_count, 2)
        self.assertEqual(self.keys(), {self.key})

    def test_corrupt_state_stops_before_listening(self):
        self.state.write_text("{")
        listen = Mock()
        self.assertNotEqual(self.consume(listen), 0)
        listen.assert_not_called()
        self.send.assert_not_called()
        self.error.assert_called_once()
        self.assertRegex(self.error.call_args.args[0], r"^[A-Z][A-Za-z ,'-]*\.$")
        self.assertEqual(self.state.read_text(), "{")

    def test_corrupt_state_restarted_many_times_reports_once(self):
        self.state.write_text("{")
        for _ in range(5):
            self.assertNotEqual(self.consume(Mock()), 0)
        self.error.assert_called_once()
        self.state.write_text("{}")
        self.assertEqual(self.consume(lambda sync: sync.syncrepl_refreshdone()), 0)
        self.state.write_text("{")
        self.assertNotEqual(self.consume(Mock()), 0)
        self.assertEqual(self.error.call_count, 3)

    def test_state_content_is_validated(self):
        for content in ('{"bad": false}', '[]', json.dumps({self.key: 1}), json.dumps({self.key.upper(): True})):
            self.state.write_text(content)
            (self.directory / "fault").unlink(missing_ok=True)
            listen = Mock()
            self.assertNotEqual(self.consume(listen), 0)
            listen.assert_not_called()
            with self.assertRaises(ValueError):
                self.app.load_state(self.state)
        self.send.assert_not_called()
        self.state.write_text(json.dumps({self.key: True}))
        self.assertEqual(self.app.load_state(self.state), {self.key: True})

    def test_repeated_disconnects_each_reconnect_no_err(self):
        from ldap import SERVER_DOWN

        calls = []

        def listen(sync):
            calls.append(1)
            sync.syncrepl_refreshdone()
            if len(calls) < 6:
                raise SERVER_DOWN()

        self.state.write_text("{}")
        self.assertEqual(self.consume(listen), 0)
        self.assertEqual(len(calls), 6)
        self.error.assert_not_called()

    def test_delivery_failures_report_once(self):
        self.state.write_text("{}")
        self.send.side_effect = smtplib.SMTPException()

        def listen(sync):
            sync.syncrepl_refreshdone()
            entry(sync, self.key, self.address)
            entry(sync, str(uuid4()), self.address)

        self.assertEqual(self.consume(listen), 0)
        self.assertEqual(self.send.call_count, 2)
        self.error.assert_called_once()
        self.assertRegex(self.error.call_args.args[0], r"^[A-Z][A-Za-z ,'-]*\.$")

    def test_fatal_exception(self):
        crash = Mock(side_effect=RuntimeError())
        for _ in range(3):
            self.assertNotEqual(self.consume(crash), 0)
        self.error.assert_called_once()
        self.assertRegex(self.error.call_args.args[0], r"^[A-Z][A-Za-z ,'-]*\.$")

    def test_all_err_messages_are_english_and_report_passes_through(self):
        from ldap import SERVER_DOWN

        self.state.write_text("{")
        self.consume(Mock())
        (self.directory / "fault").unlink()
        self.state.write_text("{}")
        self.consume(Mock(side_effect=SERVER_DOWN()))
        (self.directory / "fault").unlink()
        self.consume(Mock(side_effect=RuntimeError()))
        self.assertEqual(self.error.call_count, 3)
        for call in self.error.call_args_list:
            self.assertRegex(call.args[0], r"^[A-Z][A-Za-z ,'-]*\.$")
        with patch.dict("os.environ", {"SYSLOG_HOST": "h"}), patch.object(self.app, "syslog_err") as err:
            for call in self.error.call_args_list:
                self.app.report(call.args[0])
        self.assertEqual([c.args[1] for c in err.call_args_list],
                         [c.args[0] for c in self.error.call_args_list])

    def test_listen_binds_reader_with_ca_and_persist(self):
        import ldap
        from ldap.ldapobject import SimpleLDAPObject
        from ldap.syncrepl import SyncreplConsumer

        consumer = Mock()
        deleted = [self.key, str(uuid4())]

        def poll(conn, msgid):
            conn.syncrepl_delete(deleted)
            return False

        base = f"dc={uuid4().hex}"
        user = f"u{uuid4().hex[:8]}"
        opts = {}
        with patch.dict("os.environ", {"LDAP_BASE": base, "LDAP_URI": "ldaps://x",
                                       "LDAP_BIND_USER": user}), \
                patch.object(SimpleLDAPObject, "__init__", return_value=None), \
                patch.object(SimpleLDAPObject, "set_option", lambda self, k, v: opts.__setitem__(k, v)), \
                patch.object(SimpleLDAPObject, "simple_bind_s") as bind, \
                patch.object(SimpleLDAPObject, "unbind_s"), \
                patch.object(SyncreplConsumer, "syncrepl_search", return_value=1) as search, \
                patch.object(SyncreplConsumer, "syncrepl_poll", autospec=True, side_effect=poll), \
                patch("pathlib.Path.read_text", return_value="pw\n"):
            with self.assertRaises(ldap.SERVER_DOWN):
                self.app.listen(consumer)
        consumer.syncrepl_delete.assert_called_once_with(deleted)
        bind.assert_called_once_with(f"uid={user},ou=people,{base}", "pw")
        self.assertEqual(opts[ldap.OPT_X_TLS_CACERTFILE], "/run/ldap-ca.pem")
        self.assertEqual(opts[ldap.OPT_X_TLS_REQUIRE_CERT], ldap.OPT_X_TLS_DEMAND)
        self.assertEqual(search.call_args.args[0], f"ou=people,{base}")
        self.assertEqual(search.call_args.kwargs["mode"], "refreshAndPersist")
        self.assertIn("mail", search.call_args.kwargs["attrlist"])
        self.assertIn("gecos", search.call_args.kwargs["attrlist"])
        self.assertNotIn("cn", search.call_args.kwargs["attrlist"])


    def test_outage_survives_three_runs(self):
        from ldap import SERVER_DOWN

        down = Mock(side_effect=SERVER_DOWN())
        for attempt in range(1, 4):
            self.assertEqual(self.consume(down), 1)
            self.assertEqual(down.call_count, 3 * attempt)
            self.error.assert_called_once()

    def test_outage_recurs_after_successful_refresh(self):
        from ldap import SERVER_DOWN

        down = Mock(side_effect=SERVER_DOWN())
        self.state.write_text("{}")
        sleep = Mock(side_effect=self.advance)
        self.assertNotEqual(self.app.run(state_dir=self.directory, listen=down,
                                        send=self.send, report_err=self.error,
                                        sleep=sleep, outage_limit=3), 0)
        self.assertEqual(down.call_count, 3)
        first, second = sleep.call_args_list
        self.assertGreater(first.args[0], 0)
        self.assertGreater(second.args[0], first.args[0])
        self.error.assert_called_once()
        fault = self.directory / "fault"
        self.assertEqual(fault.read_text(), "ldap")
        original = self.state.stat().st_ino
        with self.state.open():
            self.assertEqual(self.consume(lambda sync: sync.syncrepl_refreshdone()), 0)
            self.assertNotEqual(self.state.stat().st_ino, original)
        self.assertFalse(fault.exists())
        self.assertEqual(self.consume(down), 1)
        self.assertEqual(down.call_count, 6)
        self.assertEqual(self.error.call_count, 3)

    def test_interrupted_first_refresh_restarts_without_sending(self):
        from ldap import SERVER_DOWN

        current = str(uuid4())

        def listen(sync):
            if attempts.call_count == 1:
                entry(sync, self.key, self.address)
                raise SERVER_DOWN()
            entry(sync, current, self.address)
            sync.syncrepl_refreshdone()

        attempts = Mock(side_effect=listen)
        self.assertEqual(self.consume(attempts), 0)
        self.assertEqual(self.keys(), {current})
        self.send.assert_not_called()
        self.error.assert_not_called()

    def test_syslog_err_datagram(self):
        host = uuid4().hex
        message = "Welcome mail service cannot connect."
        with patch("socket.socket") as udp:
            self.app.syslog_err(host, message)
        udp.assert_called_once_with(socket.AF_INET, socket.SOCK_DGRAM)
        sendto = udp.return_value.__enter__.return_value.sendto
        sendto.assert_called_once()
        packet, destination = sendto.call_args.args
        self.assertEqual(destination, (host, 514))
        text = packet.decode()
        priority = re.match(r"^<(\d+)>", text)
        self.assertIsNotNone(priority)
        self.assertEqual(int(priority[1]) % 8, 3)
        self.assertTrue(text.endswith(message))
        self.assertEqual(len(text.splitlines()), 1)


class ManualSendTest(unittest.TestCase):
    def setUp(self):
        import welcome

        self.app = welcome
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.directory = Path(tmp.name)
        self.state = self.directory / "notified.json"
        self.send = Mock()
        self.accounts = {}
        self.out = io.StringIO()
        self.err = io.StringIO()

    def account(self, uid, mail=None, cn=None, name=None):
        key = str(uuid4())
        self.accounts[uid] = (key, mail or "", name or uid, cn or name or uid)
        return key

    def lookup(self, uid):
        return self.accounts.get(uid)

    def manual(self, uids, dry_run=False):
        return self.app.manual_send(uids, state_dir=self.directory, lookup=self.lookup,
                                    send=self.send, dry_run=dry_run, out=self.out, err=self.err)

    def keys(self):
        return set(json.loads(self.state.read_text()))

    def test_sends_to_already_notified_account_and_keeps_mail_fault(self):
        address = f"a{uuid4().hex[:8]}@example.com"
        key = self.account("alice", address, "小明")
        self.state.write_text(json.dumps({key: True}))
        (self.directory / "fault-mail").write_text("mail")
        self.assertEqual(self.manual(["alice"]), 0)
        self.send.assert_called_once_with(address, "alice", "小明")
        self.assertEqual(self.keys(), {key})
        self.assertEqual((self.directory / "fault-mail").read_text(), "mail")

    def test_uses_ldap_uid_and_sends_once_per_account(self):
        address = f"l{uuid4().hex[:8]}@example.com"
        key = self.account("Alice", address, name="alice")
        self.accounts["alice"] = self.accounts["Alice"]
        self.state.write_text("{}")
        self.assertEqual(self.manual(["Alice", "alice"]), 0)
        self.send.assert_called_once_with(address, "alice", "alice")
        self.assertEqual(self.keys(), {key})
        self.assertEqual(self.manual(["Alice", "alice"], dry_run=True), 0)
        self.assertEqual(self.out.getvalue().count(f"alice {address}"), 1)

    def test_dry_run_does_not_need_state(self):
        address = f"m{uuid4().hex[:8]}@example.com"
        self.account("mia", address)
        self.assertEqual(self.manual(["mia"], dry_run=True), 0)
        self.assertIn(f"mia {address}", self.out.getvalue())
        self.assertFalse(self.state.exists())

    def test_mail_fault_report_waits_outside_state_lock(self):
        import threading

        address = f"n{uuid4().hex[:8]}@example.com"
        manual_key = self.account("nina", address)
        self.state.write_text("{}")
        threads = []

        def report(message):
            thread = threading.Thread(target=self.manual, args=(["nina"],))
            thread.start()
            threads.append(thread)
            thread.join(5)
            self.assertFalse(thread.is_alive())

        consumer = self.app.Consumer(self.directory, Mock(side_effect=smtplib.SMTPException()),
                                     lambda kind, message: report(message), report_recovery=Mock())
        entry(consumer, str(uuid4()), f"o{uuid4().hex[:8]}@example.com")
        self.assertEqual(len(threads), 1)
        self.assertEqual(self.keys(), {manual_key})

    def test_records_new_account_after_delivery(self):
        address = f"b{uuid4().hex[:8]}@example.com"
        key = self.account("bob", address)
        self.state.write_text("{}")

        def deliver(*args):
            self.assertEqual(self.keys(), set())

        self.send.side_effect = deliver
        self.assertEqual(self.manual(["bob"]), 0)
        self.assertEqual(self.keys(), {key})

    def test_mixed_batch_skips_missing_mail_and_unknown(self):
        address = f"c{uuid4().hex[:8]}@example.com"
        good = self.account("carol", address)
        self.account("nomail")
        self.state.write_text("{}")
        self.assertNotEqual(self.manual(["nomail", "ghost", "carol"]), 0)
        self.send.assert_called_once_with(address, "carol", "carol")
        self.assertEqual(self.keys(), {good})
        self.assertIn("nomail", self.err.getvalue())
        self.assertIn("ghost", self.err.getvalue())

    def test_delivery_failure_continues_and_is_not_recorded(self):
        first = f"d{uuid4().hex[:8]}@example.com"
        second = f"e{uuid4().hex[:8]}@example.com"
        self.account("dave", first)
        ok = self.account("erin", second)
        self.state.write_text("{}")
        self.send.side_effect = [smtplib.SMTPException(), None]
        self.assertNotEqual(self.manual(["dave", "erin"]), 0)
        self.assertEqual(self.send.call_count, 2)
        self.assertEqual(self.keys(), {ok})
        self.assertIn("dave", self.err.getvalue())

    def test_dry_run_prints_without_sending_or_writing(self):
        address = f"f{uuid4().hex[:8]}@example.com"
        self.account("frank", address)
        self.account("nomail")
        self.state.write_text("{}")
        before = self.state.stat().st_ino
        self.assertNotEqual(self.manual(["frank", "nomail"], dry_run=True), 0)
        self.send.assert_not_called()
        self.assertEqual(self.state.stat().st_ino, before)
        self.assertEqual(self.state.read_text(), "{}")
        self.assertIn(f"frank {address}", self.out.getvalue())
        self.assertNotIn("nomail", self.out.getvalue())
        self.assertIn("nomail", self.err.getvalue())

    def test_missing_state_refuses_without_creating_it(self):
        self.account("gina", "g@example.com")
        self.assertNotEqual(self.manual(["gina"]), 0)
        self.send.assert_not_called()
        self.assertFalse(self.state.exists())

    def test_corrupt_state_refuses_without_sending(self):
        self.account("hank", "h@example.com")
        self.state.write_text("{")
        self.assertNotEqual(self.manual(["hank"]), 0)
        self.send.assert_not_called()
        self.assertEqual(self.state.read_text(), "{")

    def test_lookup_error_skips_account(self):
        import ldap

        address = f"i{uuid4().hex[:8]}@example.com"
        key = self.account("ivy", address)
        self.state.write_text("{}")
        real = self.lookup

        def lookup(uid):
            if uid == "broken":
                raise ldap.OPERATIONS_ERROR()
            return real(uid)

        self.lookup = lookup
        self.assertNotEqual(self.manual(["broken", "ivy"]), 0)
        self.send.assert_called_once()
        self.assertEqual(self.keys(), {key})

    def test_manual_send_waits_for_daemon_and_both_are_recorded(self):
        import threading

        address = f"j{uuid4().hex[:8]}@example.com"
        manual_key = self.account("judy", address)
        daemon_key = str(uuid4())
        self.state.write_text("{}")
        threads = []

        def daemon_send(*args):
            thread = threading.Thread(target=self.manual, args=(["judy"],))
            thread.start()
            threads.append(thread)
            thread.join(0.3)
            self.assertTrue(thread.is_alive())

        def listen(sync):
            entry(sync, daemon_key, f"k{uuid4().hex[:8]}@example.com")

        result = self.app.run(state_dir=self.directory, listen=listen, send=daemon_send,
                              report_err=Mock(), sleep=Mock(), outage_limit=3)
        threads[0].join(5)
        self.assertFalse(threads[0].is_alive())
        self.assertEqual(result, 0)
        self.send.assert_called_once_with(address, "judy", "judy")
        self.assertEqual(self.keys(), {daemon_key, manual_key})

    def test_ldap_lookup_escapes_uid_and_normalizes_entry_uuid(self):
        import ldap

        key = uuid4()
        conn = Mock()
        conn.search_s.return_value = [
            ("uid=a,ou=people", {"uid": [b"a"], "mail": [b" a@example.com "], "gecos": [b"A"], "cn": [b"wrong"],
                                 "entryUUID": [str(key).upper().encode()]}),
            (None, ["ldaps://ref"]),
        ]
        found = self.app.ldap_lookup(conn, "ou=people,dc=x", "a*)(uid=b")
        self.assertEqual(found, (str(key), "a@example.com", "a", "A"))
        base, scope, flt, attrs = conn.search_s.call_args.args
        self.assertEqual((base, scope), ("ou=people,dc=x", ldap.SCOPE_SUBTREE))
        self.assertEqual(flt, r"(&(objectClass=posixAccount)(uid=a\2a\29\28uid=b))")
        self.assertIn("entryUUID", attrs)
        self.assertIn("gecos", attrs)
        self.assertNotIn("cn", attrs)
        conn.search_s.return_value = []
        self.assertIsNone(self.app.ldap_lookup(conn, "ou=people,dc=x", "a"))
        conn.search_s.return_value = [("uid=a,o=1", {"entryUUID": [str(key).encode()]}),
                                      ("uid=a,o=2", {"entryUUID": [str(uuid4()).encode()]})]
        with self.assertRaises(ValueError):
            self.app.ldap_lookup(conn, "ou=people,dc=x", "a")

    def test_main_dispatches_send_and_defaults_to_daemon(self):
        with patch.object(self.app, "send_command", return_value=3) as command, \
                patch.object(self.app, "daemon", return_value=1) as daemon:
            self.assertEqual(self.app.main(["send", "--dry-run", "--", "a", "b"]), 3)
            command.assert_called_once_with(["a", "b"], dry_run=True)
            daemon.assert_not_called()
            self.assertEqual(self.app.main([]), 1)
            daemon.assert_called_once_with()
