import email
import email.policy
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import welcome


PREFIX = "[Example Lab]"


class SubjectPrefixTest(unittest.TestCase):
    def send(self, subject="實驗室帳號已建立", prefix=None):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (root / "sender").write_text("sender@example.org\n")
        (root / "password").write_text("smtp-secret\n")
        (root / "template").write_text(subject + "\n{name} {uid} {link_url} {link_password} {date}\n")
        environment = {} if prefix is None else {"SUBJECT_PREFIX": prefix}
        with patch.dict(os.environ, environment), patch("smtplib.SMTP_SSL") as smtp:
            if prefix is None:
                os.environ.pop("SUBJECT_PREFIX", None)
            welcome.send_mail("user@example.org", "user", "User", "https://nas.invalid/x", "secret", 1704132000,
                              sender_file=root / "sender", password_file=root / "password",
                              template=root / "template")
        message = smtp.return_value.__enter__.return_value.send_message.call_args.args[0]
        return str(email.message_from_bytes(message.as_bytes(), policy=email.policy.default)["Subject"])

    def test_prefix_is_added(self):
        self.assertEqual(self.send(prefix=PREFIX), "[Example Lab] 實驗室帳號已建立")

    def test_prefix_is_not_repeated(self):
        self.assertEqual(self.send("[Example Lab] 實驗室帳號已建立", PREFIX), "[Example Lab] 實驗室帳號已建立")

    def test_without_prefix_subject_is_unchanged(self):
        self.assertEqual(self.send(), "實驗室帳號已建立")
        self.assertEqual(self.send(prefix=""), "實驗室帳號已建立")


if __name__ == "__main__":
    unittest.main()
