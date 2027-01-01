import json
import os
import re
import socket
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from pathlib import Path

LOG = Path("/logs/messages")
STATE = Path("/state/watch.json")
NODES = Path("/nodes") / os.environ.get("NODES_NAME", "nodes.yml")
NODE = re.compile(
    r"""^[ \t]*-\s*targets:\s*\[\s*['"]([^'"\s:]+):(\d{1,5})['"]\s*\][ \t]*(?:#.*)?\n"""
    r"""[ \t]*labels:\s*\{(?:[^,}\n]*,)*?\s*host:\s*['"]?([^'",}\s]+)['"]?\s*[,}]""", re.M)
LINE = re.compile(r"^<\d+>1 (\S+) (\S+) (\S+)")


def nodes(*, check_counts=False):
    data = NODES.read_text()
    result = {}
    for address, port, name in NODE.findall(data):
        if 0 < int(port) <= 65535:
            result[name.casefold()] = (name, address, int(port))
    if check_counts:
        names = ", ".join(target[0] for target in result.values())
        print(f"Parsed {len(result)} hosts: {names}")
        expected = len(re.findall(r"^[ \t]*(?:-[ \t]*)?targets:", data, re.M))
        if len(result) < expected:
            raise ValueError(f"nodes.yml: parsed {len(result)} hosts for {expected} targets")
    if not result:
        raise ValueError("no hosts in nodes.yml")
    return result


def reachable(target):
    _, address, port = target
    try:
        with socket.create_connection((address, port), timeout=2):
            return True
    except (OSError, UnicodeError):
        return False


def check():
    with LOG.open("rb") as source:
        source.read(1)
    if not any(map(reachable, nodes(check_counts=True).values())):
        raise ValueError("no host is reachable")
    if time.time() - STATE.stat().st_mtime > 300:
        raise ValueError("watch.json is stale")


def load(info):
    try:
        state = json.loads(STATE.read_text())
        for key in ("inode", "offset"):
            if type(state[key]) is not int or state[key] < 0:
                raise ValueError(key)
        for key, host in state["hosts"].items():
            name, address, port = host["target"]
            if (name.casefold() != key or not isinstance(address, str)
                    or type(port) is not int or not 0 < port <= 65535
                    or type(host["up"]) is not bool
                    or (host["resumed"] is not None and host["since"] is None)):
                raise ValueError(key)
            for field in ("last", "connected", "since", "resumed"):
                value = host[field]
                if field in ("since", "resumed") and value is None:
                    continue
                if type(value) not in (float, int) or value < 0:
                    raise ValueError(field)
                try:
                    datetime.fromtimestamp(value)
                except OSError as error:
                    raise ValueError(field) from error
        return state
    except FileNotFoundError:
        pass
    except (ValueError, KeyError, TypeError, AttributeError, OverflowError, RecursionError):
        STATE.replace(STATE.with_name("watch.json.bad"))
    return dict(inode=info.st_ino, offset=info.st_size, hosts={})


def save(state):
    tmp = STATE.with_suffix(".tmp")
    with tmp.open("w") as out:
        json.dump(state, out)
        out.flush()
        os.fsync(out.fileno())
    tmp.replace(STATE)


def read_log(source, state, now, first):
    info = os.fstat(source.fileno())
    if info.st_ino != state["inode"] or info.st_size < state["offset"]:
        state.update(inode=info.st_ino, offset=0)
    source.seek(state["offset"])
    for line in source:
        if not line.endswith(b"\n"):
            break
        state["offset"] = source.tell()
        match = LINE.match(line.decode(errors="replace"))
        if not match or match[3].split(":")[0].split("[")[0] == "syslog-watch":
            continue
        host = state["hosts"].get(match[2].casefold())
        if host is None:
            continue
        received = now
        if first:
            try:
                received = min(now, datetime.fromisoformat(match[1]).timestamp())
            except (ValueError, OverflowError, OSError):
                continue
        host["last"] = max(host["last"], received)
        if host["since"] is not None and host["resumed"] is None:
            host["resumed"] = received


def read_logs(current, state, now, first):
    inode = os.fstat(current.fileno()).st_ino
    if inode != state["inode"]:
        found = False
        for path in sorted(LOG.parent.glob("messages_*")):
            old_inode = path.stat().st_ino
            if old_inode == inode:
                break
            if old_inode == state["inode"]:
                found = True
            if found:
                with path.open("rb") as old:
                    read_log(old, state, now, first)
    read_log(current, state, now, first)


def stamp(when):
    return datetime.fromtimestamp(when).strftime("%Y-%m-%d %H:%M")


def message(events, minutes, resumed):
    count = len(events)
    if count == 1:
        name, since, received = events[0]
        if resumed:
            return f"Syslog resumed: {name} is sending logs again at {stamp(received)} (silent since {stamp(since)})."
        return f"Syslog silent: {name} is up but has sent no logs to the NAS since {stamp(since)}."
    names = ", ".join(event[0] for event in events[:5])
    if count > 5:
        names += f" and {count - 5} more"
    if resumed:
        return f"Syslog resumed: {count} hosts are sending logs again: {names}."
    return f"Syslog silent: {count} hosts are up but have sent no logs to the NAS for {minutes} min: {names}."


def syslog_err(when, text):
    packet = f"<27>{when:%b %e %H:%M:%S} {socket.gethostname()} syslog-watch: {text}"
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
        udp.sendto(packet.encode(), (os.environ["SYSLOG_HOST"], 514))


class Watch:
    def __init__(self, started):
        self.started = started
        self.minutes = int(os.environ.get("SILENCE_MINUTES", "120"))
        self.state = None
        self.first = True

    def poll(self, now):
        with LOG.open("rb") as current:
            if self.state is None:
                self.state = load(os.fstat(current.fileno()))
            previous = self.state["hosts"]
            try:
                targets = nodes()
            except (OSError, ValueError) as error:
                print(f"Keeping previous nodes: {error}", file=sys.stderr)
                targets = {key: host["target"] for key, host in previous.items()}
            hosts = {}
            for key, target in targets.items():
                if key in previous:
                    hosts[key] = dict(previous[key], target=target)
                else:
                    hosts[key] = dict(target=target, last=now, connected=now, up=True,
                                      since=None, resumed=None)
            state = dict(self.state, hosts=hosts)
            if hosts:
                read_logs(current, state, now, self.first)

        silent, resumed = [], []
        with ThreadPoolExecutor() as pool:
            for host, up in zip(hosts.values(), pool.map(reachable, targets.values())):
                if up and not host["up"]:
                    host["connected"] = now
                host["up"] = up
                if not up:
                    continue
                name = host["target"][0]
                since = max(host["last"], host["connected"], self.started)
                if host["resumed"] is not None:
                    resumed.append((name, host["since"], host["resumed"]))
                    host.update(since=None, resumed=None)
                elif host["since"] is None and now - since >= self.minutes * 60:
                    host["since"] = since
                    silent.append((name, since, None))

        save(state)
        self.state = state
        self.first = False
        for events, recovery in ((silent, False), (resumed, True)):
            if events:
                try:
                    syslog_err(datetime.fromtimestamp(now), message(events, self.minutes, recovery))
                except OSError as error:
                    print(error, file=sys.stderr)


def main():
    watch = Watch(time.time())
    while True:
        try:
            watch.poll(time.time())
        except OSError as error:
            print(error, file=sys.stderr)
        time.sleep(60)


if __name__ == "__main__":
    main()
