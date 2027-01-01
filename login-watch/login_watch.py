import ipaddress
import json
import math
import os
import re
import shutil
import socket
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

LOG = Path("/logs/messages")
STATE = Path("/state/watch.json")
CONF = Path("/conf")
LEASES = Path("/leases")
DEVICES = Path("/devices.txt")
REPEATED = re.compile(r"message repeated (\d{1,9}) times:\s*\[\s*(.*)\]")


def syslog_err(when, message):
    packet = f"<27>{when:%b %e %H:%M:%S} {socket.gethostname()} login-watch: {message}"
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
        udp.sendto(packet.encode(), (os.environ["SYSLOG_HOST"], 514))


def clean(value):
    return "".join(c for c in value if c.isprintable()).strip()[:64]


def field(pattern, block):
    match = re.search(pattern, block)
    return match[1] if match else ""


def blocks(directory, glob, pattern):
    for path in sorted(directory.glob(glob)):
        try:
            data = path.read_text(errors="replace")
        except FileNotFoundError:
            continue
        quoted = {}

        def mask(match):
            token = f'"{len(quoted)}"'
            quoted[token] = re.sub(r'\\(["\\])', r'\1', match[0][1:-1])
            return token

        masked = re.sub(r'"(?:[^"\\]|\\.)*(?:"|\Z)', mask, data)
        for block in re.findall(pattern, masked):
            yield block, quoted


def device(ip, when):
    mac = hostname = ""
    for block, quoted in blocks(CONF, "dhcpd*.conf", r"\bhost\s+\S+\s*\{([^{}]*)\}"):
        if field(r"fixed-address\s+([^;\s]+)", block) == ip:
            name = clean(quoted.get(field(r'#dev_name\s+("\d+")', block), ""))
            if name:
                return name
            mac = field(r"hardware\s+ethernet\s+([^;\s]+)", block)
            break

    utc = when.astimezone(timezone.utc).strftime("%Y/%m/%d %H:%M:%S")
    latest = ""
    for block, quoted in blocks(LEASES, "*.leases", rf"\blease\s+{re.escape(ip)}\s*\{{([^{{}}]*)\}}"):
        start = field(r"starts\s+\d+\s+([^;]+)", block)
        end = field(r"ends\s+(?:\d+\s+)?([^;]+)", block)
        if start and latest <= start <= utc and (end == "never" or utc < end):
            latest = start
            mac = field(r"hardware\s+ethernet\s+([^;\s]+)", block) or mac
            hostname = clean(quoted.get(field(r'client-hostname\s+("\d+")', block), ""))
    if mac and DEVICES.is_file():
        digits = re.sub("[^a-f0-9]", "", mac.lower())
        if len(digits) == 12:
            pattern = r"[:.\s-]*".join(digits)
            for line in DEVICES.read_text(errors="replace").splitlines():
                match = re.match(rf'\s*{pattern}[\s,;:=|]+(.+)', line, re.I)
                if match and clean(match[1]):
                    return clean(match[1])
    return f"{hostname} (self-reported)" if hostname else "unknown device"


def parse(message):
    repeated = REPEATED.fullmatch(message)
    if repeated:
        if not int(repeated[1]):
            return
        message = repeated[2].rstrip()
    if message.startswith(("Accepted ", "Failed publickey ")):
        prefix, separator, suffix = message.partition(" ssh2: ")
        if separator:
            if not re.fullmatch(r"\S+ (?:SHA256|MD5):\S+|"
                                r"\S+-CERT SHA256:\S+ ID .+ \(serial [0-9]+\) CA \S+ SHA256:\S+", suffix):
                return
            message = prefix + " ssh2"
    login = re.fullmatch(r"(Failed password|Failed publickey|Accepted \S+) for (?:invalid user )?(.+) "
                         r"from (\S+) port ([0-9]+) ssh2", message)
    if login:
        action, user, ip, port = login.groups()
        method = {"Failed password": "password", "Failed publickey": "key"}.get(action, "accepted")
    else:
        end = re.fullmatch(r"(?:Connection (?:closed|reset) by|Disconnected from|Disconnecting) "
                           r"(?:authenticating|invalid) user (.+) (\S+) port ([0-9]+)"
                           r"(?:: Too many authentication failures)? \[preauth\]", message)
        if not end:
            return
        user, ip, port = end.groups()
        method = "end"
    try:
        ip = str(ipaddress.ip_address(ip))
    except ValueError:
        return
    count = int(repeated[1]) if repeated and method == "password" else 1
    return ip, user, port, method, 0 if method == "accepted" else count


def timestamp(stamp):
    return datetime.fromisoformat(stamp).timestamp()


def confirm_key(state, connection, stamp, now):
    entry = state["pending"].pop(connection)
    host, ip, port = json.loads(connection)
    return record(state, host, ip, entry["user"], "key", 1, stamp, now)


def sudo_event(message, host, missing):
    if message.startswith("pam_unix(sudo:auth):"):
        missing.pop(host, None)
        if message.startswith("pam_unix(sudo:auth): auth could not identify password"):
            missing[host] = True
        return
    skip = missing.pop(host, False)
    failure = re.fullmatch(r"pam_sss\(sudo:auth\): authentication failure;.*\suser=(\S+)", message)
    if failure and not skip:
        return "local", failure[1], 1
    success = re.match(r"(\S+)\s*:\s*(?:TTY=.*?;\s*)?PWD=.*?;\s*USER=.*?;\s*COMMAND=", message)
    if success and "incorrect password" not in message and "(command continued)" not in message:
        return "local", success[1], 0


def notify(state, source, group, now):
    limit = int(os.environ.get("ALERT_MAX", "3"))
    alerts = state.setdefault("alerts", {})
    suppressed = state.setdefault("suppressed", {})
    times = [t for t in alerts.get(source, []) if now - t < 600]
    if now < suppressed.get(source, 0) or len(times) >= limit:
        group["silent"] = True
        if now >= suppressed.get(source, 0):
            suppressed[source] = now + 600
            return f"Login failures from {source} exceeded {limit} alerts, further alerts suppressed for 10 minutes."
        return
    alerts[source] = times + [now]
    return f"Login failed 3 times: {group['target']} since {group['since']}."


def process(state, line):
    match = re.match(r"<\d+>1 (\S+) (\S+) (sshd(?:-session)?|sudo) \S+ - - \3(?:\[\d+\])?:\s*(.*)", line)
    if not match:
        return []
    stamp, host, program, message = match.groups()
    message = message.rstrip()
    try:
        when = datetime.fromisoformat(stamp)
        event_time = when.timestamp()
    except (ValueError, OverflowError, OSError):
        return []
    now = time.time()
    if event_time > now + 300:
        event_time = now
        when = datetime.fromtimestamp(now, when.tzinfo)
        stamp = when.isoformat()
    cleanup = state.get("cleanup", 0)
    if now >= cleanup or cleanup > now + 60:
        state["groups"] = {k: g for k, g in state["groups"].items() if now - g["last"] < 1800}
        state["alerts"] = {k: v for k, v in state.get("alerts", {}).items() if v and now - v[-1] < 600}
        state["suppressed"] = {k: t for k, t in state.get("suppressed", {}).items() if t > now}
        state["cleanup"] = now + 60
        state["counted"] = {k: t for k, t in state.get("counted", {}).items() if now - t < 1800}
    alerts = list(confirm_expired(state, event_time, now))
    alert = process_event(state, host, program, message, stamp, event_time, now)
    if alert:
        alerts.append(alert)
    return alerts


def process_event(state, host, program, message, stamp, event_time, now):
    if program == "sudo":
        event = sudo_event(message, host, state.setdefault("missing", {}))
        if event:
            ip, user, count = event
            return record(state, host, ip, user, "sudo", count, stamp, now)
        return
    event = parse(message)
    if not event:
        return
    ip, user, port, method, count = event
    connection = json.dumps([host, ip, port])
    pending = state.setdefault("pending", {})
    counted = state.setdefault("counted", {})
    if method == "key":
        if connection in counted:
            return
        if connection not in pending or event_time < timestamp(pending[connection]["stamp"]):
            pending[connection] = {"user": user, "stamp": stamp}
            if len(pending) > 1000:
                del pending[min(pending, key=lambda k: timestamp(pending[k]["stamp"]))]
        return
    if method == "end":
        counted.pop(connection, None)
        if connection in pending:
            return confirm_key(state, connection, stamp, now)
        return
    pending.pop(connection, None)
    if method == "password":
        counted[connection] = now
    else:
        counted.pop(connection, None)
        for other, entry in list(pending.items()):
            if (entry["user"] == user and json.loads(other)[:2] == [host, ip]
                    and timestamp(entry["stamp"]) < event_time):
                del pending[other]
    return record(state, host, ip, user, method, count, stamp, now)


def record(state, host, ip, user, method, count, stamp, now):
    when = datetime.fromisoformat(stamp)
    event_time = when.timestamp()
    stale = now - event_time > 1800
    groups = state["groups"]
    kind = "sudo" if method == "sudo" else "ssh"
    source = host if kind == "sudo" else ip
    key = json.dumps([ip, host, user, kind])
    if key not in groups or now - groups[key]["last"] >= 1800:
        groups[key] = {"times": []}
    group = groups[key]
    if not count:
        del groups[key]
        if stale or group.get("silent") or now < state.get("suppressed", {}).get(source, 0):
            return
        if "target" in group:
            return when, f"Login recovered at {when:%H:%M}: {group['target']}, failing since {group['since']}."
        return
    group["last"] = max(event_time, group.get("last", event_time))
    if "target" in group:
        return
    methods = group.get("methods", ["password"] * len(group["times"]))
    attempts = [(t, m) for t, m in zip(group["times"], methods) if abs(event_time - timestamp(t)) <= 600]
    attempts.extend([(stamp, method)] * min(count, 3))
    attempts.sort(key=lambda item: timestamp(item[0]))
    group["times"] = [t for t, m in attempts]
    group["methods"] = [m for t, m in attempts]
    if len(attempts) >= 3:
        group["since"] = datetime.fromisoformat(group["times"][0]).strftime("%H:%M")
        origin = "local" if kind == "sudo" else f"{device(ip, when)} ({ip})"
        label = "sudo" if kind == "sudo" else "ssh " + " and ".join(sorted(set(group["methods"])))
        group["target"] = f"{origin} -> {host} as {clean(user)} ({label})"
        if stale:
            group["silent"] = True
            return
        alert = notify(state, source, group, now)
        if alert:
            return when, alert


def number(value):
    return type(value) in (int, float) and math.isfinite(value)


def load():
    state = json.loads(STATE.read_text())
    for key in ("inode", "offset"):
        maximum = 2**64 if key == "inode" else 2**63
        if type(state[key]) is not int or not 0 <= state[key] < maximum:
            raise ValueError(key)
    if not number(state.get("cleanup", 0)):
        raise ValueError("cleanup")
    if not all(number(t) for t in state.get("suppressed", {}).values()):
        raise ValueError("timestamp")
    if not all(v is True for v in state.get("missing", {}).values()):
        raise ValueError("missing")
    pending = state.get("pending", {})
    if not isinstance(pending, dict) or len(pending) > 1000:
        raise ValueError("pending")
    for connection, entry in pending.items():
        parts = json.loads(connection)
        if (not isinstance(parts, list) or len(parts) != 3 or not all(isinstance(p, str) and p for p in parts)
                or not parts[2].isdigit() or not isinstance(entry, dict)
                or not isinstance(entry.get("user"), str) or not isinstance(entry.get("stamp"), str)):
            raise ValueError("pending")
        ipaddress.ip_address(parts[1])
        timestamp(entry["stamp"])
    if not all(number(t) for t in state.get("counted", {}).values()):
        raise ValueError("counted")
    for times in state.get("alerts", {}).values():
        if not isinstance(times, list) or not all(number(t) for t in times):
            raise ValueError("alerts")
    for group in state["groups"].values():
        if not number(group["last"]) or not isinstance(group["times"], list):
            raise ValueError("group")
        if "methods" in group:
            methods = group["methods"]
            if (not isinstance(methods, list) or len(methods) != len(group["times"])
                    or any(m not in ("key", "password", "sudo") for m in methods)):
                raise ValueError("methods")
        for stamp in group["times"]:
            datetime.fromisoformat(stamp).timestamp()
        if type(group.get("silent", False)) is not bool:
            raise ValueError("silent")
        if len(group["times"]) >= 3 or "target" in group or "since" in group:
            if not isinstance(group["target"], str) or not isinstance(group["since"], str):
                raise ValueError("target")
    return state


def save(state):
    tmp = STATE.with_suffix(".tmp")
    with tmp.open("w") as out:
        json.dump(state, out)
        out.flush()
        os.fsync(out.fileno())
    tmp.replace(STATE)


def save_and_send(state, alerts):
    save(state)
    for alert in alerts:
        try:
            syslog_err(*alert)
        except OSError as error:
            print(error, file=sys.stderr)


def read_log(source, state, final=False):
    info = os.fstat(source.fileno())
    saved_offset = None
    if info.st_ino == state["inode"]:
        if info.st_size < state["offset"]:
            state["offset"] = 0
        source.seek(state["offset"])
    for line in source:
        if not final and not line.endswith(b"\n"):
            break
        alerts = process(state, line.decode(errors="replace"))
        state.update(inode=info.st_ino, offset=source.tell())
        if alerts:
            save_and_send(state, alerts)
            saved_offset = state["offset"]
    return saved_offset


def confirm_expired(state, cutoff, now):
    pending = state.get("pending", {})
    expired = [k for k, entry in pending.items() if cutoff - timestamp(entry["stamp"]) >= 180]
    for connection in sorted(expired, key=lambda k: timestamp(pending[k]["stamp"])):
        state.setdefault("counted", {})[connection] = now
        first = datetime.fromisoformat(pending[connection]["stamp"])
        stamp = datetime.fromtimestamp(first.timestamp() + 180, first.tzinfo).isoformat()
        alert = confirm_key(state, connection, stamp, now)
        if alert:
            yield alert


def expire_pending(state, dirty=False):
    now = time.time()
    pending = state.get("pending", {})
    before = len(pending)
    alerts = list(confirm_expired(state, now, now))
    if dirty or len(pending) != before:
        save_and_send(state, alerts)


STATE_ERRORS = (FileNotFoundError, ValueError, KeyError, TypeError, AttributeError, OverflowError, RecursionError)


def poll():
    try:
        current = LOG.open("rb")
    except FileNotFoundError:
        try:
            state = load()
        except STATE_ERRORS:
            return
        expire_pending(state)
        return
    with current:
        info = os.fstat(current.fileno())
        try:
            state = load()
        except STATE_ERRORS as error:
            corrupt = not isinstance(error, FileNotFoundError)
            alerts = []
            if corrupt:
                shutil.copyfile(STATE, STATE.with_name(STATE.name + ".bad"))
                alerts.append((datetime.now(), "Login watch state was corrupt and has been reset."))
            save_and_send(dict(inode=info.st_ino, offset=info.st_size, groups={}, pending={}), alerts)
            return
        before = state["inode"], state["offset"]
        if info.st_ino != state["inode"]:
            found = False
            for path in sorted(LOG.parent.glob("messages_*")):
                inode = path.stat().st_ino
                if inode == info.st_ino:
                    break
                if inode == state["inode"]:
                    found = True
                if found:
                    with path.open("rb") as old:
                        read_log(old, state, final=True)
            state.update(inode=info.st_ino, offset=0)
        saved_offset = read_log(current, state)
        dirty = before != (state["inode"], state["offset"]) and saved_offset != state["offset"]
        expire_pending(state, dirty)


def main():
    while True:
        try:
            poll()
        except OSError as error:
            print(error, file=sys.stderr)
        time.sleep(1)


if __name__ == "__main__":
    main()
