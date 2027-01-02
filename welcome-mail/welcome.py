import argparse
import fcntl
import json
import os
import secrets
import smtplib
import socket
import ssl
import string
import sys
import time
import uuid
from contextlib import contextmanager
from datetime import date
from email.message import EmailMessage
from functools import partial
from pathlib import Path

import ldap
import ldap.dn
import ldap.filter

from share_link import ShareLinkError, ShareLinks, ShareLoginError, ssid_pattern


_unwritten_faults = {}
STATE_ERROR = "Welcome mail service cannot read or write its state or config files."


def share_login(directory, user):
    links = ShareLinks(directory / "share-links.tsv", "welcome-mail", os.environ["SYSLOG_HOST"],
                       directory_locked=True)
    with Path("/run/share-password").open("rb") as source:
        links.login(user, source.readline().rstrip(b"\r\n"))
    return links


def deliver_mail(address, uid, name, **options):
    directory = Path("/state")
    pending = directory / "pending-link.json"
    user = os.environ["SHARE_USER"]
    path = os.environ["SHARE_PATH"]
    links = share_login(directory, user)
    try:
        snapshot = json.loads(pending.read_text())
    except FileNotFoundError:
        pass
    except ValueError as exc:
        raise ShareLinkError("Invalid pending link snapshot") from exc
    else:
        if (not isinstance(snapshot, dict) or set(snapshot) != {"user", "path", "ssids"} or
                not isinstance(snapshot["user"], str) or not snapshot["user"] or
                not isinstance(snapshot["path"], str) or not snapshot["path"] or
                not isinstance(snapshot["ssids"], list) or
                not all(isinstance(key, str) and ssid_pattern.fullmatch(key) for key in snapshot["ssids"])):
            raise ShareLinkError("Invalid pending link snapshot")
        if snapshot["user"] != user:
            raise ShareLinkError("Pending link snapshot belongs to a different share user")
        for key in links.ssids(snapshot["path"]).difference(snapshot["ssids"]):
            links.revoke(key)
        pending.unlink()

    password = "".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(16))
    write_state(pending, {"user": user, "path": path, "ssids": sorted(links.ssids(path))})
    url, key, expiry = links.create(uid, 7, path, password)
    try:
        send_mail(address, uid, name, url, password, expiry, **options)
    except Exception:
        links.revoke(key, uid, expiry)
        pending.unlink()
        raise
    pending.unlink()


def send_mail(address, uid, name, url, password, expiry, *, sender_file, password_file, template):
    sender = sender_file.read_text().strip()
    subject, body = template.read_text().split("\n", 1)
    prefix = os.environ.get("SUBJECT_PREFIX", "")
    if prefix and not subject.startswith(prefix):
        subject = f"{prefix} {subject}"
    message = EmailMessage()
    message["From"] = sender
    message["To"] = address
    message["Subject"] = subject
    message.set_content(body.format(uid=uid, name=name, link_url=url,
                                    link_password=password, date=date.fromtimestamp(expiry).isoformat()))
    with smtplib.SMTP_SSL("smtp.gmail.com", 465, context=ssl.create_default_context(),
                          timeout=30) as smtp:
        smtp.login(sender, password_file.read_text().strip())
        smtp.send_message(message)


def syslog_err(host, message):
    packet = f"<27>{time.strftime('%b %e %H:%M:%S')} {socket.gethostname()} welcome-mail: {message}"
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
        udp.sendto(packet.encode(), (host, 514))


def load_state(path):
    with open(path, encoding="utf-8") as source:
        state = json.load(source)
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
        started = path.stat().st_mtime_ns
    except OSError:
        return None, None
    try:
        kind = path.read_text(encoding="utf-8").strip()
    except (OSError, UnicodeDecodeError):
        kind = None
    return kind, started


def write_fault(path, kind, started):
    tmp = path.with_suffix(f".{uuid.uuid4().hex}.tmp")
    try:
        tmp.write_text(kind)
        os.utime(tmp, ns=(started, started))
        os.replace(tmp, path)
    except OSError:
        tmp.unlink(missing_ok=True)
        raise


def local_minute(timestamp):
    return time.strftime("%Y-%m-%d %H:%M", time.localtime(timestamp))


class LoginRound:
    def __init__(self, directory, report_err):
        self.fault = directory / "fault-login"
        self.report_err = report_err
        self.blocked = False
        self.needs_probe = self.fault.exists()

    def ready(self):
        if not self.needs_probe:
            return not self.blocked
        try:
            share_login(self.fault.parent, os.environ["SHARE_USER"])
        except (ShareLinkError, OSError) as exc:
            print(f"{type(exc).__name__}: {exc}", file=sys.stderr)
            if isinstance(exc, ShareLoginError):
                self.needs_probe = False
                self.blocked = True
            return False
        self.needs_probe = False
        fmt = "%Y-%m-%d %H:%M"
        try:
            start = time.localtime(int(self.fault.read_text()))
        except (OSError, ValueError, OverflowError):
            start = time.localtime(self.fault.stat().st_mtime)
        recovered = time.localtime(time.time())
        self.fault.unlink()
        self.report_err("Welcome mail service can log in to the NAS again, "
                        f"failed at {time.strftime(fmt, start)}, recovered at {time.strftime(fmt, recovered)}.")
        return True

    def refused(self):
        self.blocked = True
        if not self.fault.exists():
            self.fault.write_text(str(int(time.time())))
            self.report_err("Welcome mail service cannot log in to the NAS, new accounts are waiting.")


class Consumer:
    def __init__(self, directory, send, report_err, login=None, *, report_recovery):
        self.login = login
        self.state = directory / "notified.json"
        self.fault = directory / "fault"
        self.mail_fault = directory / "fault-mail"
        self.refreshed = False
        self.send = send
        self.report_err = report_err
        self.report_recovery = report_recovery
        self.failed_accounts = set()
        self.lock = partial(state_lock, directory)
        self.initial = not self.state.exists()
        self.notified = {} if self.initial else load_state(self.state)

    def save(self):
        write_state(self.state, self.notified)

    def clear_fault(self, path):
        _, started = read_fault(path)
        if started is None:
            return
        subject = "delivery" if path == self.mail_fault else "service"
        recovered = local_minute(time.time())
        since = local_minute(started / 1_000_000_000)
        try:
            self.report_recovery(f"Welcome mail {subject} recovered at {recovered} (failing since {since}).")
        except OSError:
            return
        path.unlink(missing_ok=True)
        _unwritten_faults.pop(path, None)

    def check_mail_recovery(self):
        if self.refreshed and not self.failed_accounts:
            self.clear_fault(self.mail_fault)

    def syncrepl_refreshdone(self):
        with self.lock():
            if not self.initial:
                self.notified = load_state(self.state)
            self.failed_accounts.difference_update(self.notified)
            self.save()
            if self.login:
                self.login.ready()
        self.initial = False
        self.clear_fault(self.fault)
        self.refreshed = True
        self.check_mail_recovery()

    def syncrepl_entry(self, dn, attrs, uuid):
        if self.initial:
            self.notified[uuid] = True
            return
        with self.lock():
            delivered = self.deliver(attrs, uuid)
        if delivered is False:
            self.report_err("mail", "Welcome mail delivery failed.")

    def syncrepl_delete(self, uuids):
        self.failed_accounts.difference_update(uuids)
        self.check_mail_recovery()

    def deliver(self, attrs, uuid):
        self.notified = load_state(self.state)
        address, uid, name = account_fields(attrs)
        if not address:
            self.failed_accounts.discard(uuid)
            self.check_mail_recovery()
            return None
        if uuid in self.notified:
            return None
        self.failed_accounts.add(uuid)
        if self.login and not self.login.ready():
            return False if self.login.needs_probe else None
        self.save()
        try:
            self.send(address, uid, name)
        except (OSError, ValueError, ShareLinkError) as exc:
            if isinstance(exc, ShareLinkError):
                print(f"{type(exc).__name__}: {exc}", file=sys.stderr)
            if isinstance(exc, ShareLoginError) and self.login:
                self.login.refused()
                return None
            return False
        self.notified[uuid] = True
        self.save()
        self.failed_accounts.discard(uuid)
        self.check_mail_recovery()
        return True


def account_fields(attrs):
    address = (attrs.get("mail") or [b""])[0].decode().strip()
    uid = attrs["uid"][0].decode()
    name = (attrs.get("gecos") or [b""])[0].decode().strip() or uid
    return address, uid, name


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
        key, address, uid, name = found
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
                send(address, uid, name)
            except (OSError, ValueError, ShareLinkError) as exc:
                print(f"{uid}: mail delivery failed.", file=err)
                if isinstance(exc, ShareLinkError):
                    print(f"{type(exc).__name__}: {exc}", file=err)
                if isinstance(exc, ShareLoginError):
                    return 1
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


def run(*, state_dir, listen, send, report_err, sleep=time.sleep, outage_limit=180):
    def report_once(kind, message, since=None):
        fault = state_dir / ("fault-mail" if kind == "mail" else "fault")
        previous, started = read_fault(fault)
        if previous == kind:
            return
        if started is None:
            started = since or int(time.time() * 1_000_000_000)
        report_err(message)
        for attempt in range(2):
            try:
                write_fault(fault, kind, started)
            except OSError:
                if attempt == 0:
                    _unwritten_faults[fault] = kind, started
                    sleep(3600)
                continue
            _unwritten_faults.pop(fault, None)
            return

    attempts = 0
    down_since = None
    try:
        login = LoginRound(state_dir, report_err)
        while True:
            consumer = Consumer(state_dir, send, report_once, login, report_recovery=report_err)
            try:
                listen(consumer)
                return 0
            except (ldap.SERVER_DOWN, ldap.TIMEOUT):
                if consumer.refreshed or down_since is None:
                    attempts = 0
                    down_since = time.monotonic()
                    failed_at = int(time.time() * 1_000_000_000)
                remaining = outage_limit - (time.monotonic() - down_since)
                if remaining <= 0:
                    break
                sleep(min(2 ** attempts, 30, remaining))
                attempts += 1
        report_once("ldap", "Welcome mail service cannot reach the LDAP server.", failed_at)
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
               conn.search_s(people, ldap.SCOPE_SUBTREE, flt, ["uid", "mail", "gecos", "entryUUID"])
               if dn is not None]
    if not results:
        return None
    if len(results) > 1:
        raise ValueError("Multiple LDAP entries")
    attrs = results[0][1]
    if not attrs.get("entryUUID"):
        raise ValueError("Missing entryUUID")
    key = str(uuid.UUID(attrs["entryUUID"][0].decode()))
    address, uid, name = account_fields({"uid": [uid.encode()], **attrs})
    return key, address, uid, name


def listen(consumer):
    from ldap.ldapobject import SimpleLDAPObject
    from ldap.syncrepl import SyncreplConsumer

    class Connection(SimpleLDAPObject, SyncreplConsumer):
        syncrepl_entry = consumer.syncrepl_entry
        syncrepl_delete = consumer.syncrepl_delete
        syncrepl_refreshdone = consumer.syncrepl_refreshdone

    conn = Connection(os.environ["LDAP_URI"])
    try:
        people = bind(conn)
        msgid = conn.syncrepl_search(people, ldap.SCOPE_SUBTREE, mode="refreshAndPersist",
                                     filterstr="(objectClass=posixAccount)",
                                     attrlist=["uid", "mail", "gecos"])
        while conn.syncrepl_poll(msgid=msgid):
            pass
        raise ldap.SERVER_DOWN()
    finally:
        conn.unbind_s()


def report(message):
    syslog_err(os.environ["SYSLOG_HOST"], message)


def mailer():
    return partial(deliver_mail, sender_file=Path("/run/mail-sender"),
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
