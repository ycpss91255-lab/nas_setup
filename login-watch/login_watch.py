import json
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
            yield from re.findall(pattern, path.read_text(errors="replace"))
        except FileNotFoundError:
            continue


def device(ip, when):
    mac = hostname = ""
    for block in blocks(CONF, "dhcpd*.conf", r"\bhost\s+\S+\s*\{([^{}]*)\}"):
        if field(r"fixed-address\s+([^;\s]+)", block) == ip:
            name = clean(field(r'#dev_name\s+"([^"]*)"', block))
            if name:
                return name
            mac = field(r"hardware\s+ethernet\s+([^;\s]+)", block)
            break

    utc = when.astimezone(timezone.utc).strftime("%Y/%m/%d %H:%M:%S")
    latest = ""
    for block in blocks(LEASES, "*.leases", rf"\blease\s+{re.escape(ip)}\s*\{{([^{{}}]*)\}}"):
        start = field(r"starts\s+\d+\s+([^;]+)", block)
        end = field(r"ends\s+(?:\d+\s+)?([^;]+)", block)
        if start and latest <= start <= utc and (end == "never" or utc < end):
            latest = start
            mac = field(r"hardware\s+ethernet\s+([^;\s]+)", block) or mac
            hostname = clean(field(r'client-hostname\s+"([^"]*)"', block))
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
    if program == "sudo":
        failure = re.match(r"(\S+)\s*:\s*(\d{1,9}) incorrect password attempts?\s*;", message)
        if failure and int(failure[2]):
            return "local", failure[1], int(failure[2])
        success = re.match(r"(\S+)\s*:\s*TTY=.*;\s*COMMAND=", message)
        if success and "incorrect password" not in message:
            return "local", success[1], 0
    else:
        repeated = re.match(r"message repeated (\d{1,9}) times:\s*\[\s*(.*)\]", message)
        if repeated:
            if not int(repeated[1]):
                return
            message = repeated[2]
        failure = re.match(r"Failed password for (?:invalid user )?(.+?) from (\S+) port \d+", message)
        if failure:
            connections[pid] = now
            return failure[2], failure[1], int(repeated[1]) if repeated else 1
        closed = re.match(r"Connection closed by authenticating user (.+?) (\S+) port \d+ \[preauth\]", message)
        if closed and now - connections.pop(pid, now - 1800) >= 1800:
            return closed[2], closed[1], 1
        success = re.match(r"Accepted \S+ for (.+?) from (\S+)", message)
        if success:
            connections.pop(pid, None)
            return success[2], success[1], 0


def process(state, line):
    match = re.match(r"<\d+>1 (\S+) (\S+) (sshd|sudo) (\S+) - - \3(?:\[\d+\])?:\s*(.*)", line)
    if not match:
        return
    stamp, host, program, pid, message = match.groups()
    try:
        when = datetime.fromisoformat(stamp)
    except ValueError:
        return
    now = when.timestamp()
    groups = state["groups"]
    connections = state["connections"]
    if now >= state.get("cleanup", 0):
        groups = state["groups"] = {k: g for k, g in groups.items() if now - g["last"] < 1800}
        connections = state["connections"] = {k: t for k, t in connections.items() if now - t < 1800}
        state["cleanup"] = now + 60
    pid = f"{host} {pid}"
    event = parse(program, message, connections, pid, now)
    if not event:
        return
    ip, user, count = event
    kind = "ssh" if program == "sshd" else "sudo"
    key = json.dumps([ip, host, user, kind])
    if key not in groups or now - groups[key]["last"] >= 1800:
        groups[key] = {"times": []}
    group = groups[key]
    if not count:
        del groups[key]
        if "target" in group:
            return when, f"Login recovered at {when:%H:%M}: {group['target']}, failing since {group['since']}."
        return
    group["last"] = now
    if "target" in group:
        return
    times = [t for t in group["times"] if now - datetime.fromisoformat(t).timestamp() <= 600]
    times.extend([stamp] * min(count, 3))
    group["times"] = times
    if len(times) >= 3:
        group["since"] = datetime.fromisoformat(times[0]).strftime("%H:%M")
        source = "local" if kind == "sudo" else f"{device(ip, when)} ({ip})"
        group["target"] = f"{source} -> {host} as {clean(user)} ({kind})"
        return when, f"Login failed 3 times: {group['target']} since {group['since']}."


def load():
    return json.loads(STATE.read_text())


def save(state):
    tmp = STATE.with_suffix(".tmp")
    tmp.write_text(json.dumps(state))
    tmp.replace(STATE)


def read_log(source, state, final=False):
    inode = os.fstat(source.fileno()).st_ino
    if inode == state["inode"]:
        source.seek(state["offset"])
    for line in source:
        if not final and not line.endswith(b"\n"):
            break
        alert = process(state, line.decode(errors="replace"))
        state.update(inode=inode, offset=source.tell())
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
        if not STATE.exists():
            save(dict(inode=info.st_ino, offset=info.st_size, groups={}, connections={}))
            return
        state = load()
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


if __name__ == "__main__":
    while True:
        poll()
        time.sleep(1)
