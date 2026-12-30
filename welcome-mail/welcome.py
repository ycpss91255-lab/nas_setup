import json
import os
import smtplib
import socket
import ssl
import sys
import time
from email.message import EmailMessage
from functools import partial
from pathlib import Path

import ldap


STATE_ERROR = "帳號通知服務無法讀寫狀態或設定檔。"


def send_mail(address, uid, cn, *, nas_url, sender, password_file, template):
    subject, body = template.read_text().split("\n", 1)
    message = EmailMessage()
    message["From"] = sender
    message["To"] = address
    message["Subject"] = subject
    message.set_content(body.format(uid=uid, cn=cn, nas_url=nas_url))
    with smtplib.SMTP_SSL("smtp.gmail.com", 465, context=ssl.create_default_context(),
                          timeout=30) as smtp:
        smtp.login(sender, password_file.read_text().strip())
        smtp.send_message(message)


def syslog_err(host, message):
    packet = f"<27>{time.strftime('%b %e %H:%M:%S')} {socket.gethostname()} welcome-mail: {message}"
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
        udp.sendto(packet.encode(), (host, 514))


class Consumer:
    def __init__(self, directory, send, report_err):
        self.state = directory / "notified.json"
        self.outage = directory / "ldap-down"
        self.send = send
        self.report_err = report_err
        self.initial = not self.state.exists()
        self.notified = {} if self.initial else json.loads(self.state.read_text())
        if not isinstance(self.notified, dict):
            raise ValueError("Invalid notified.json")

    def save(self):
        tmp = self.state.with_suffix(".tmp")
        tmp.write_text(json.dumps(self.notified))
        tmp.replace(self.state)

    def syncrepl_refreshdone(self):
        if self.initial:
            self.save()
            self.initial = False
        self.outage.unlink(missing_ok=True)

    def syncrepl_entry(self, dn, attrs, uuid):
        if self.initial:
            self.notified[uuid] = True
            return
        address = attrs.get("mail", [b""])[0].decode().strip()
        if uuid in self.notified or not address:
            return
        uid = attrs["uid"][0].decode()
        cn = attrs.get("cn", [b""])[0].decode() or uid
        try:
            self.send(address, uid, cn)
        except (OSError, ValueError):
            self.report_err("Welcome mail delivery failed for a new lab account.")
            return
        self.notified[uuid] = True
        self.save()


def run(*, state_dir, listen, send, report_err, sleep=time.sleep, max_attempts=3):
    try:
        for attempt in range(max_attempts):
            consumer = Consumer(state_dir, send, report_err)
            try:
                listen(consumer)
                return 0
            except (ldap.SERVER_DOWN, ldap.TIMEOUT):
                if attempt + 1 < max_attempts:
                    sleep(2 ** attempt)
        if not consumer.outage.exists():
            report_err("Welcome mail cannot connect to the LDAP server.")
            consumer.outage.touch()
    except (ValueError, OSError):
        report_err(STATE_ERROR)
    except Exception as exc:
        print(type(exc).__name__, file=sys.stderr)
        report_err("The welcome mail service stopped unexpectedly.")
    return 1


def listen(consumer):
    from ldap.ldapobject import SimpleLDAPObject
    from ldap.syncrepl import SyncreplConsumer

    class Connection(SimpleLDAPObject, SyncreplConsumer):
        syncrepl_entry = consumer.syncrepl_entry
        syncrepl_refreshdone = consumer.syncrepl_refreshdone

    people = "ou=people," + os.environ["LDAP_BASE"]
    conn = Connection(os.environ["LDAP_URI"])
    try:
        conn.set_option(ldap.OPT_NETWORK_TIMEOUT, 15)
        conn.set_option(ldap.OPT_X_TLS_CACERTFILE, "/run/ldap-ca.pem")
        conn.set_option(ldap.OPT_X_TLS_REQUIRE_CERT, ldap.OPT_X_TLS_DEMAND)
        conn.set_option(ldap.OPT_X_TLS_NEWCTX, 0)
        password = Path("/run/ldap-password").read_text().strip()
        if not password:
            raise ValueError("Missing LDAP password")
        conn.simple_bind_s("uid=ldap-reader," + people, password)
        msgid = conn.syncrepl_search(people, ldap.SCOPE_SUBTREE, mode="refreshAndPersist",
                                     filterstr="(objectClass=posixAccount)",
                                     attrlist=["uid", "mail", "cn"])
        while conn.syncrepl_poll(msgid=msgid):
            pass
        raise ldap.SERVER_DOWN()
    finally:
        conn.unbind_s()


def report(message):
    if message == STATE_ERROR:
        print(message, file=sys.stderr)
        message = "Welcome mail cannot read or write its state or configuration."
    syslog_err(os.environ["SYSLOG_HOST"], message)


if __name__ == "__main__":
    send = partial(send_mail, nas_url=os.environ["NAS_URL"], sender=os.environ["MAIL_SENDER"],
                   password_file=Path("/run/mail-app-pw"), template=Path("/app/template.txt"))
    sys.exit(run(state_dir=Path("/state"), listen=listen, send=send, report_err=report))
