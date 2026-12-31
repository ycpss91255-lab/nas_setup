import argparse
import fcntl
import json
import os
import smtplib
import socket
import ssl
import string
import sys
import time
import uuid
from contextlib import contextmanager
from email.message import EmailMessage
from functools import partial
from pathlib import Path

import ldap
import ldap.dn
import ldap.filter


_unwritten_faults = {}
STATE_ERROR = "Welcome mail service cannot read or write its state or config files."


def render(text, values):
    formatter = string.Formatter()
    blocks = []
    for block in text.split("\n\n"):
        fields = (name for _, name, _, _ in formatter.parse(block) if name is not None)
        if all((values.get(name) or '').strip() for name in fields):
            blocks.append(block.format(**values))
    return "\n\n".join(blocks)


def send_mail(address, uid, cn, *, nas_url, sender_file, password_file, template, site=None):
    sender = sender_file.read_text().strip()
    subject, body = template.read_text().split("\n", 1)
    message = EmailMessage()
    message["From"] = sender
    message["To"] = address
    message["Subject"] = subject
    message.set_content(render(body, {**(site or {}), "uid": uid, "cn": cn, "nas_url": nas_url}))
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


def write_state(path, notified):
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(notified))
    tmp.replace(path)


@contextmanager
def state_lock(directory):
    fd = os.open(directory, os.O_RDONLY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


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
        self.lock = partial(state_lock, directory)
        self.initial = not self.state.exists()
        self.notified = {} if self.initial else load_state(self.state)

    def save(self):
        write_state(self.state, self.notified)

    def clear_fault(self, path):
        path.unlink(missing_ok=True)
        _unwritten_faults.pop(path, None)

    def syncrepl_refreshdone(self):
        with self.lock():
            if not self.initial:
                self.notified = load_state(self.state)
            self.save()
        self.initial = False
        self.clear_fault(self.fault)
        self.refreshed = True

    def syncrepl_entry(self, dn, attrs, uuid):
        if self.initial:
            self.notified[uuid] = True
            return
        with self.lock():
            delivered = self.deliver(attrs, uuid)
        if delivered is False:
            self.report_err("mail", "Welcome mail delivery failed.")

    def deliver(self, attrs, uuid):
        self.notified = load_state(self.state)
        address, uid, cn = account_fields(attrs)
        if not address or uuid in self.notified:
            return None
        self.save()
        try:
            self.send(address, uid, cn)
        except (OSError, ValueError):
            return False
        self.notified[uuid] = True
        self.save()
        self.clear_fault(self.mail_fault)
        return True


def account_fields(attrs):
    address = (attrs.get("mail") or [b""])[0].decode().strip()
    uid = attrs["uid"][0].decode()
    cn = attrs.get("cn", [b""])[0].decode() or uid
    return address, uid, cn


def manual_send(uids, *, state_dir, lookup, send, dry_run=False, out=sys.stdout, err=sys.stderr):
    state = state_dir / "notified.json"
    if not dry_run:
        try:
            load_state(state)
        except (OSError, ValueError):
            print("notified.json is missing or invalid; wait for the first sync to finish.", file=err)
            return 1
    failed = False
    seen = set()
    for uid in uids:
        try:
            found = lookup(uid)
        except (ldap.LDAPError, OSError, ValueError):
            print(f"{uid}: LDAP lookup failed, skipped.", file=err)
            failed = True
            continue
        if found is None:
            print(f"{uid}: account not found, skipped.", file=err)
            failed = True
            continue
        key, address, uid, cn = found
        if key in seen:
            continue
        seen.add(key)
        if not address:
            print(f"{uid}: no mail address, skipped.", file=err)
            failed = True
            continue
        if dry_run:
            print(f"{uid} {address}", file=out)
            continue
        with state_lock(state_dir):
            try:
                notified = load_state(state)
                write_state(state, notified)
            except (OSError, ValueError):
                print("notified.json cannot be read or written; stopped.", file=err)
                return 1
            try:
                send(address, uid, cn)
            except (OSError, ValueError):
                print(f"{uid}: mail delivery failed.", file=err)
                failed = True
                continue
            notified[key] = True
            try:
                write_state(state, notified)
            except OSError:
                print(f"{uid}: mail sent but notified.json was not updated.", file=err)
                failed = True
                continue
        print(f"{uid}: sent to {address}", file=out)
    return 1 if failed else 0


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


def bind(conn):
    people = "ou=people," + os.environ["LDAP_BASE"]
    conn.set_option(ldap.OPT_NETWORK_TIMEOUT, 15)
    conn.set_option(ldap.OPT_X_TLS_CACERTFILE, "/run/ldap-ca.pem")
    conn.set_option(ldap.OPT_X_TLS_REQUIRE_CERT, ldap.OPT_X_TLS_DEMAND)
    conn.set_option(ldap.OPT_X_TLS_NEWCTX, 0)
    password = Path("/run/ldap-password").read_text().strip()
    if not password:
        raise ValueError("Missing LDAP password")
    user = ldap.dn.escape_dn_chars(os.environ["LDAP_BIND_USER"])
    conn.simple_bind_s(f"uid={user},{people}", password)
    return people


def ldap_lookup(conn, people, uid):
    flt = ldap.filter.filter_format("(&(objectClass=posixAccount)(uid=%s))", [uid])
    results = [(dn, attrs) for dn, attrs in
               conn.search_s(people, ldap.SCOPE_SUBTREE, flt, ["uid", "mail", "cn", "entryUUID"])
               if dn is not None]
    if not results:
        return None
    if len(results) > 1:
        raise ValueError("Multiple LDAP entries")
    attrs = results[0][1]
    if not attrs.get("entryUUID"):
        raise ValueError("Missing entryUUID")
    key = str(uuid.UUID(attrs["entryUUID"][0].decode()))
    address, uid, cn = account_fields({"uid": [uid.encode()], **attrs})
    return key, address, uid, cn


def listen(consumer):
    from ldap.ldapobject import SimpleLDAPObject
    from ldap.syncrepl import SyncreplConsumer

    class Connection(SimpleLDAPObject, SyncreplConsumer):
        syncrepl_entry = consumer.syncrepl_entry
        syncrepl_refreshdone = consumer.syncrepl_refreshdone

    conn = Connection(os.environ["LDAP_URI"])
    try:
        people = bind(conn)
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


def mailer():
    keys = ("SMB_HOST", "RESOURCE_DIR", "WIFI_SSID", "SSH_PREFIX", "ADMIN_CONTACT")
    site = {key.lower(): os.environ.get(key, "") for key in keys}
    return partial(send_mail, nas_url=os.environ["NAS_URL"], site=site,
                   sender_file=Path("/run/mail-sender"),
                   password_file=Path("/run/mail-app-pw"), template=Path("/app/template.txt"))


def daemon():
    return run(state_dir=Path("/state"), listen=listen, send=mailer(), report_err=report)


def send_command(uids, *, dry_run):
    from ldap.ldapobject import SimpleLDAPObject

    conn = SimpleLDAPObject(os.environ["LDAP_URI"])
    try:
        try:
            people = bind(conn)
        except (ldap.LDAPError, OSError, ValueError):
            print("Cannot bind to the LDAP server.", file=sys.stderr)
            return 1
        return manual_send(uids, state_dir=Path("/state"), lookup=partial(ldap_lookup, conn, people),
                           send=mailer(), dry_run=dry_run)
    finally:
        conn.unbind_s()


def main(argv):
    if argv[:1] != ["send"]:
        return daemon()
    parser = argparse.ArgumentParser(prog="welcome.py send")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("uids", nargs="+")
    args = parser.parse_args(argv[1:])
    return send_command(list(dict.fromkeys(args.uids)), dry_run=args.dry_run)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
