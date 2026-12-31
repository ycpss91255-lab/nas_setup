import ipaddress
import json
import math
import os
import re
import socket
import time
from datetime import datetime, timezone
from pathlib import Path

LOG = Path("/logs/messages")
STATE = Path("/state/watch.json")
CONF = Path("/conf")
LEASES = Path("/leases")
DEVICES = Path("/devices.txt")
REPEATED = re.compile(r"message repeated (\d{1,9}) times:\s*\[\s*(.*)\]")
CLOSED = re.compile(r"Connection closed by authenticating user (.+) (\S+) port \d+ \[preauth\]")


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


def parse(program, message, connections, pid, now):
    repeated = REPEATED.fullmatch(message)
    if repeated:
        if not int(repeated[1]):
            return
        message = repeated[2].rstrip()
    if message.startswith("Accepted "):
        prefix, separator, suffix = message.partition(" ssh2: ")
        if separator:
            if not re.fullmatch(r"\S+ (?:SHA256|MD5):\S+|"
                                r"\S+-CERT SHA256:\S+ ID .+ \(serial [0-9]+\) CA \S+ SHA256:\S+", suffix):
                return
            message = prefix + " ssh2"
    login = re.fullmatch(r"(Failed password|Accepted \S+) for (?:invalid user )?(.+) from (\S+) port \d+ ssh2", message)
    closed = CLOSED.fullmatch(message)
    if login:
        method, user, ip = login.groups()
    elif closed and os.environ["COUNT_CLOSED"] == "yes":
        user, ip = closed.groups()
    else:
        return
    try:
        ip = str(ipaddress.ip_address(ip))
    except ValueError:
        return
    if closed:
        if now - connections.pop(pid, now - 1800) >= 1800:
            return ip, user, 1
    elif method == "Failed password":
        connections[pid] = now
        return ip, user, int(repeated[1]) if repeated else 1
    else:
        connections.pop(pid, None)
        return ip, user, 0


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
    match = re.match(r"<\d+>1 (\S+) (\S+) (sshd(?:-session)?|sudo) (\S+) - - \3(?:\[\d+\])?:\s*(.*)", line)
    if not match:
        return
    stamp, host, program, pid, message = match.groups()
    message = message.rstrip()
    try:
        when = datetime.fromisoformat(stamp)
        event_time = when.timestamp()
    except (ValueError, OverflowError, OSError):
        return
    now = time.time()
    if event_time > now + 300:
        event_time = now
        when = datetime.fromtimestamp(now, when.tzinfo)
        stamp = when.isoformat()
    stale = now - event_time > 1800
    groups = state["groups"]
    connections = state["connections"]
    cleanup = state.get("cleanup", 0)
    if now >= cleanup or cleanup > now + 60:
        if program != "sudo" and os.environ["COUNT_CLOSED"] == "no":
            repeated = REPEATED.fullmatch(message)
            if CLOSED.fullmatch(repeated[2].rstrip() if repeated else message):
                return
        groups = state["groups"] = {k: g for k, g in groups.items() if now - g["last"] < 1800}
        connections = state["connections"] = {k: t for k, t in connections.items() if now - t < 1800}
        state["alerts"] = {k: v for k, v in state.get("alerts", {}).items() if v and now - v[-1] < 600}
        state["suppressed"] = {k: t for k, t in state.get("suppressed", {}).items() if t > now}
        state["cleanup"] = now + 60
    if program == "sudo":
        kind = "sudo"
        event = sudo_event(message, host, state.setdefault("missing", {}))
    else:
        kind = "ssh"
        event = parse(program, message, connections, f"{host} {pid}", now)
    if not event:
        return
    ip, user, count = event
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
    group["last"] = event_time
    if "target" in group:
        return
    times = [t for t in group["times"] if abs(event_time - datetime.fromisoformat(t).timestamp()) <= 600]
    times.extend([stamp] * min(count, 3))
    group["times"] = times
    if len(times) >= 3:
        group["since"] = datetime.fromisoformat(times[0]).strftime("%H:%M")
        origin = "local" if kind == "sudo" else f"{device(ip, when)} ({ip})"
        group["target"] = f"{origin} -> {host} as {clean(user)} ({kind})"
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
    for values in (state["connections"], state.get("suppressed", {})):
        if not all(number(t) for t in values.values()):
            raise ValueError("timestamp")
    if not all(v is True for v in state.get("missing", {}).values()):
        raise ValueError("missing")
    for times in state.get("alerts", {}).values():
        if not isinstance(times, list) or not all(number(t) for t in times):
            raise ValueError("alerts")
    for group in state["groups"].values():
        if not number(group["last"]) or not isinstance(group["times"], list):
            raise ValueError("group")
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


def read_log(source, state, final=False):
    info = os.fstat(source.fileno())
    if info.st_ino == state["inode"]:
        if info.st_size < state["offset"]:
            state["offset"] = 0
        source.seek(state["offset"])
    for line in source:
        if not final and not line.endswith(b"\n"):
            break
        alert = process(state, line.decode(errors="replace"))
        state.update(inode=info.st_ino, offset=source.tell())
        if alert:
            syslog_err(*alert)
            save(state)


def poll():
    try:
        current = LOG.open("rb")
    except FileNotFoundError:
        return
    with current:
        info = os.fstat(current.fileno())
        try:
            state = load()
        except (FileNotFoundError, ValueError, KeyError, TypeError, AttributeError, OverflowError, RecursionError) as error:
            corrupt = not isinstance(error, FileNotFoundError)
            if corrupt:
                STATE.replace(STATE.with_name(STATE.name + ".bad"))
            save(dict(inode=info.st_ino, offset=info.st_size, groups={}, connections={}))
            if corrupt:
                syslog_err(datetime.now(), "Login watch state was corrupt and has been reset.")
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
        read_log(current, state)
        if before != (state["inode"], state["offset"]):
            save(state)


def main():
    if os.environ.get("COUNT_CLOSED") not in ("yes", "no"):
        raise SystemExit("Invalid COUNT_CLOSED: expected yes or no")
    while True:
        poll()
        time.sleep(1)


if __name__ == "__main__":
    main()
