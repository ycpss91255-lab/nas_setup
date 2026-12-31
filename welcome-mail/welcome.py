import json
import os
import smtplib
import socket
import ssl
import sys
import time
import uuid
from email.message import EmailMessage
from functools import partial
from pathlib import Path

import ldap


_unwritten_faults = {}
STATE_ERROR = "Welcome mail service cannot read or write its state or config files."


def send_mail(address, uid, cn, *, nas_url, sender_file, password_file, template):
    sender = sender_file.read_text().strip()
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


def load_state(path):
    state = json.loads(Path(path).read_text())
    if not isinstance(state, dict) or any(
        value is not True or str(uuid.UUID(key)) != key for key, value in state.items()
    ):
        raise ValueError("Invalid notified.json")
    return state


def read_fault(path):
    if path in _unwritten_faults:
        return _unwritten_faults[path]
    try:
        return path.read_text().strip()
    except OSError:
        return None


class Consumer:
    def __init__(self, directory, send, report_err):
        self.state = directory / "notified.json"
        self.fault = directory / "fault"
        self.mail_fault = directory / "fault-mail"
        self.refreshed = False
        self.send = send
        self.report_err = report_err
        self.initial = not self.state.exists()
        self.notified = {} if self.initial else load_state(self.state)

    def save(self):
        tmp = self.state.with_suffix(".tmp")
        tmp.write_text(json.dumps(self.notified))
        tmp.replace(self.state)

    def clear_fault(self, path):
        path.unlink(missing_ok=True)
        _unwritten_faults.pop(path, None)

    def syncrepl_refreshdone(self):
        if not self.initial:
            self.notified = load_state(self.state)
        self.save()
        self.initial = False
        self.clear_fault(self.fault)
        self.refreshed = True

    def syncrepl_entry(self, dn, attrs, uuid):
        if not self.initial:
            self.notified = load_state(self.state)
        if self.initial:
            self.notified[uuid] = True
            return
        address = (attrs.get("mail") or [b""])[0].decode().strip()
        if not address or uuid in self.notified:
            return
        uid = attrs["uid"][0].decode()
        cn = attrs.get("cn", [b""])[0].decode() or uid
        self.save()
        try:
            self.send(address, uid, cn)
        except (OSError, ValueError):
            self.report_err("mail", "Welcome mail delivery failed.")
            return
        self.notified[uuid] = True
        self.save()
        self.clear_fault(self.mail_fault)


def run(*, state_dir, listen, send, report_err, sleep=time.sleep, max_attempts=3):
    def report_once(kind, message):
        fault = state_dir / ("fault-mail" if kind == "mail" else "fault")
        if read_fault(fault) == kind:
            return
        report_err(message)
        try:
            fault.write_text(kind)
        except OSError:
            _unwritten_faults[fault] = kind
            sleep(3600)
        else:
            _unwritten_faults.pop(fault, None)

    failures = 0
    try:
        while failures < max_attempts:
            consumer = Consumer(state_dir, send, report_once)
            try:
                listen(consumer)
                return 0
            except (ldap.SERVER_DOWN, ldap.TIMEOUT):
                failures = 0 if consumer.refreshed else failures + 1
                if failures < max_attempts:
                    sleep(2 ** max(0, failures - 1))
        report_once("ldap", "Welcome mail service cannot reach the LDAP server.")
    except (ValueError, OSError):
        report_once("state", STATE_ERROR)
    except Exception as exc:
        print(type(exc).__name__, file=sys.stderr)
        report_once("crash", "Welcome mail service stopped unexpectedly.")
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
    syslog_err(os.environ["SYSLOG_HOST"], message)


if __name__ == "__main__":
    send = partial(send_mail, nas_url=os.environ["NAS_URL"],
                   sender_file=Path("/run/mail-sender"),
                   password_file=Path("/run/mail-app-pw"), template=Path("/app/template.txt"))
    sys.exit(run(state_dir=Path("/state"), listen=listen, send=send, report_err=report))
